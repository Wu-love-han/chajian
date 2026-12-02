/**
 * Desktop whale-girl — host half (local addition to the pet plugin).
 *
 * Spawns ONE native window process (`float-pet.ps1`: Windows PowerShell + WPF,
 * transparent / borderless / always-on-top) that renders the pet's sprite2d
 * atlas and speaks a line-delimited JSON protocol over stdio:
 *
 *   host -> window : {"type":"state","phaseKey","phase","line","session","title",
 *                     "notice","affinity","level"}
 *                    {"type":"notice","text"} | {"type":"quit"}
 *   window -> host : {"type":"ready"} | {"type":"prompt","text"}
 *                    {"type":"quit"} | {"type":"log","message"} | {"type":"error","message"}
 *
 * Every push is ALSO written to `state.json`, so a window started without a
 * host pipe (standalone, or after the user closed it) still shows live
 * progress. Progress comes from the official durable session vocabulary
 * (`session/event`) plus the process-local `agent/assistant-stream`
 * publication — the same two inputs the in-GUI pet uses.
 *
 * Affinity: every completed turn (`turn/end` with `reason.kind === 'completed'`)
 * is one point, persisted to `~/.dsh/float-pet/affinity.json` as
 * `{"turns":N,"level":M,"updatedAt":"ISO"}`; one level per
 * AFFINITY_TURNS_PER_LEVEL turns (level starts at 0). The two fields ride along
 * in every state push, so the bubble can show `Lv.M · N 轮`.
 *
 * Nothing here calls a model: the window is a view, and its chat box forwards
 * text through `sessionController.prompt`, i.e. exactly the message the user
 * would have typed in the main GUI (no extra token spend).
 *
 * @module dsh-float-pet
 */

import { spawn } from 'node:child_process'
import { appendFileSync, existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs'
import { homedir } from 'node:os'
import { basename, dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'

const HERE = dirname(fileURLToPath(import.meta.url))
const HOME_DIR = join(homedir(), '.dsh', 'float-pet')
const DEFAULT_LOG = join(HOME_DIR, 'float-pet.log')
const DEFAULT_POSITION = join(HOME_DIR, 'position.json')
const DEFAULT_STATE = join(HOME_DIR, 'state.json')
const DEFAULT_AFFINITY = join(HOME_DIR, 'affinity.json')
const DEFAULT_SCRIPT = join(HERE, 'float-pet.ps1')
const DEFAULT_SPRITE = join(HERE, 'float-pet-sheet.png')
const DEFAULT_ANIM = join(HERE, 'float-pet-anim.json')
const DEFAULT_AVATAR = join(HERE, 'float-pet-avatar.png')
const DEFAULT_LINES = join(HERE, 'float-pet-lines.json')

/** Minimum gap between non-forced pushes, in ms (stream deltas are chatty). */
const PUSH_MIN_GAP_MS = 400

/** Completed turns that make up one affinity level. */
export const AFFINITY_TURNS_PER_LEVEL = 5

/** Affinity points cap (keeps the persisted counter sane). */
export const AFFINITY_MAX = 999999999

/** Level implied by a raw completed-turn count (0 turns -> level 0). */
export function affinityLevelOf(turns) {
  const safe = Number.isFinite(turns) ? Math.max(0, Math.floor(turns)) : 0
  return Math.floor(Math.min(AFFINITY_MAX, safe) / AFFINITY_TURNS_PER_LEVEL)
}


/**
 * Project one durable session event into the pet's phase.
 * `key` drives the animation, `phase`/`line` the bubble copy.
 * @param event - a `session/event` payload.
 * @returns the label triple, or undefined for events the window does not show.
 */
export function projectSessionEvent(event) {
  const type = event === null || event === undefined ? '' : String(event.type)
  switch (type) {
    case 'turn/start':
      return { key: 'waiting', phase: '准备中', line: '收到指令，准备中…' }
    case 'step/start':
      return { key: 'waiting', phase: '等待模型', line: '等待模型响应…' }
    case 'assistant/message':
      return { key: 'review', phase: '整理回复', line: '整理回复…' }
    case 'tool/call': {
      const name = event?.data?.name === undefined ? '未知工具' : String(event.data.name)
      return { key: 'tool', phase: '调用工具', line: '调用工具 ' + name }
    }
    case 'tool/result': {
      const failed = event?.data?.error !== undefined || event?.data?.message?.isError === true
      return failed
        ? { key: 'failed', phase: '出错', line: '工具报错，正在处理…' }
        : { key: 'thinking', phase: '思考中', line: '工具完成，继续思考…' }
    }
    case 'turn/end': {
      const kind = event?.data?.reason?.kind === undefined ? '' : String(event.data.reason.kind)
      if (kind === 'completed') return { key: 'done', phase: '完成', line: '这一轮完成了 ✓' }
      if (kind === 'blocked') return { key: 'waiting', phase: '等待确认', line: '等待你的确认或授权' }
      if (kind === 'error' || kind === 'max-tokens' || kind === 'interrupted') {
        return { key: 'failed', phase: '失败', line: '本轮结束：' + kind }
      }
      return { key: 'idle', phase: '空闲', line: '空闲' }
    }
    default:
      return undefined
  }
}

/**
 * Project one live assistant-stream frame into the pet's phase.
 * @param frame - an `agent/assistant-stream` frame.
 * @returns the label triple, or undefined for frames that change nothing.
 */
export function projectStreamFrame(frame) {
  if (frame === null || frame === undefined || frame.type !== 'chunk') return undefined
  const chunk = frame.chunk
  if (chunk === null || chunk === undefined) return undefined
  if (chunk.type === 'reasoning-delta' && typeof chunk.text === 'string' && chunk.text !== '') {
    return { key: 'thinking', phase: '思考中', line: '正在推理…' }
  }
  if (chunk.type === 'text-delta' && typeof chunk.text === 'string' && chunk.text !== '') {
    return { key: 'review', phase: '写回复', line: '正在写回复…' }
  }
  return undefined
}

/** 展示在窗口里的回复正文上限（字符）。 */
export const REPLY_MAX_CHARS = 600

/**
 * Join the text blocks of an assistant message content array.
 * @param content - `AssistantMessage.content` (array of parts).
 * @returns the visible text, or '' when there is none.
 */
export function assistantTextOf(content) {
  if (!Array.isArray(content)) return ''
  const parts = []
  for (const block of content) {
    if (block === null || block === undefined || typeof block !== 'object') continue
    if (block.type === 'text' && typeof block.text === 'string' && block.text !== '') parts.push(block.text)
  }
  return parts.join('\n').trim()
}

/** Shrink text to the window's budget, keeping the head. */
export function clampReply(text) {
  const value = typeof text === 'string' ? text.trim() : ''
  if (value.length <= REPLY_MAX_CHARS) return value
  return value.slice(0, REPLY_MAX_CHARS - 1) + '…'
}

/**
 * Parse the `ask_user_question` arguments into a compact question list.
 *
 * Deliberately lenient: this deployment runs the tool in LEGACY mode, so the
 * `userQuestions` session projection stays empty and the arguments string is
 * the only place the questions exist. Anything unparseable just yields no
 * questions, and the window still shows "he is asking something".
 *
 * `questions[].id` is kept because the ANSWER payload must name the QUESTION id
 * (`{answers:[{id,selected}]}`), not the tool call id - feeding the callId there
 * is silently rejected.
 * @param raw - `tool/call` `arguments` (a JSON string).
 * @returns `{ text, options, questions }` for the window, or undefined.
 */
export function parseAsk(raw) {
  if (typeof raw !== 'string' || raw.trim() === '') return undefined
  let parsed
  try {
    parsed = JSON.parse(raw)
  } catch {
    return undefined
  }
  const list = Array.isArray(parsed?.questions) ? parsed.questions : undefined
  if (list === undefined) return undefined
  const lines = []
  const options = []
  const questions = []
  for (const item of list) {
    if (item === null || item === undefined || typeof item !== 'object') continue
    const question = typeof item.question === 'string' ? item.question.trim() : ''
    const header = typeof item.header === 'string' ? item.header.trim() : ''
    if (question !== '') lines.push(header === '' ? question : header + '：' + question)
    else if (header !== '') lines.push(header)
    const labels = []
    if (Array.isArray(item.options)) {
      for (const option of item.options) {
        if (option === null || option === undefined || typeof option !== 'object') continue
        const label = typeof option.label === 'string' ? option.label.trim() : ''
        if (label === '') continue
        labels.push(label)
        options.push(label)
      }
    }
    questions.push({ id: String(item.id ?? ''), options: labels })
  }
  const text = lines.length === 0 ? '' : lines.join('\n')
  if (text === '' && options.length === 0) return undefined
  return {
    text: text === '' ? '（有个问题要你回答）' : text,
    options: options.slice(0, 6),
    questions: questions.filter((q) => q.id !== ''),
  }
}

/**
 * Install the desktop whale-girl window on the pet plugin's host context.
 * Never throws: a broken window must not take the pet or the host down.
 * @param ctx - the host context (uses `on`, `effect`, `sessionController`).
 * @param options - test seams: command/args/spawn/now/logPath/statePath/...
 * @returns a handle exposing the live state and stop() (or undefined when skipped).
 */
export function installFloatPet(ctx, options = {}) {
  const opts = options === null || options === undefined ? {} : options
  const logPath = opts.logPath ?? DEFAULT_LOG
  const statePath = opts.statePath ?? DEFAULT_STATE
  const affinityPath = opts.affinityPath ?? DEFAULT_AFFINITY
  const now = typeof opts.now === 'function' ? opts.now : () => Date.now()
  const log = (message) => {
    try {
      mkdirSync(dirname(logPath), { recursive: true })
      appendFileSync(logPath, '[' + new Date().toISOString() + '] ' + message + '\n')
    } catch {
      /* logging must never break the window */
    }
  }

  try {
    if (process.platform !== 'win32' && opts.force !== true) {
      log('skipped: not win32')
      return undefined
    }
    const scriptPath = opts.scriptPath ?? DEFAULT_SCRIPT
    if (opts.force !== true && opts.command === undefined && !existsSync(scriptPath)) {
      log('skipped: window script missing at ' + scriptPath)
      return undefined
    }

    const affinity = readFloatPetAffinity(affinityPath)
    const state = {
      phaseKey: 'idle',
      phase: '空闲',
      line: '等待会话活动…',
      session: '',
      title: '鲸鱼娘',
      notice: '',
      // 最近一条助手正文（截断后显示在窗口里）——「AI 输出什么我能看到」
      reply: '',
      // 正在等回答的提问：'' = 没有；否则是要显示的问题文本
      ask: '',
      // 当前提问的 callId + 问题清单，窗口回答案时要用
      askCallId: '',
      askOptions: [],
      askQuestions: [],
      affinity: affinity.turns,
      level: affinity.level,
    }
    let child
    let stopped = false
    let lastPushAt = 0
    let trailing
    let trackedSessionId
    let lastStateWrite = 0

    const handle = {
      state,
      get child() {
        return child
      },
      stop,
      push,
    }

    /** Write one protocol line to the window; false when there is no window. */
    function write(message) {
      if (child === undefined || child.stdin === undefined || child.stdin.destroyed) return false
      try {
        child.stdin.write(JSON.stringify(message) + '\n')
        return true
      } catch (error) {
        log('stdin write failed: ' + describe(error))
        return false
      }
    }

    /** Mirror the state to disk so a standalone window can poll it. */
    function persistState(stamp) {
      try {
        mkdirSync(dirname(statePath), { recursive: true })
        writeFileSync(statePath, JSON.stringify({ ...state, at: stamp }), 'utf8')
        lastStateWrite = stamp
      } catch (error) {
        log('state persist failed: ' + describe(error))
      }
    }

    function clearTrailing() {
      if (trailing !== undefined) {
        clearTimeout(trailing)
        trailing = undefined
      }
    }

    /**
     * Push the current state to the window and to state.json. A forced push
     * always goes out; an unforced one inside the cadence window is coalesced
     * into a single trailing push, so a fast stream cannot flood the pipe and
     * the state the pet ends up showing is never stale.
     */
    function push(force) {
      const stamp = now()
      if (force !== true && stamp - lastPushAt < PUSH_MIN_GAP_MS) {
        if (trailing === undefined) {
          trailing = setTimeout(() => {
            trailing = undefined
            push(true)
          }, PUSH_MIN_GAP_MS)
          trailing.unref?.()
        }
        return false
      }
      clearTrailing()
      const ok = write({ type: 'state', ...state })
      if (ok) lastPushAt = stamp
      if (stamp - lastStateWrite >= 200) persistState(stamp)
      return ok
    }

    /** Show a transient notice line in the bubble. */
    function notify(text) {
      state.notice = text ?? ''
      push(true)
      persistState(now())
    }

    /**
     * One completed turn = one affinity point. Bumps the in-memory counters,
     * mirrors them into the state (so the bubble shows `Lv.M · N 轮`) and
     * persists them; a failing disk write must never break the pet.
     */
    function recordTurnCompletion() {
      affinity.turns = Math.min(AFFINITY_MAX, affinity.turns + 1)
      affinity.level = affinityLevelOf(affinity.turns)
      affinity.updatedAt = new Date(now()).toISOString()
      state.affinity = affinity.turns
      state.level = affinity.level
      try {
        mkdirSync(dirname(affinityPath), { recursive: true })
        writeFileSync(affinityPath, JSON.stringify({
          turns: affinity.turns,
          level: affinity.level,
          updatedAt: affinity.updatedAt,
        }), 'utf8')
      } catch (error) {
        log('affinity persist failed: ' + describe(error))
      }
      log('affinity: turns=' + affinity.turns + ' level=' + affinity.level)
    }

    /** Track which session and workspace the window reports on. */
    /**
     * Human-facing label for the tracked session.
     *
     * DSH session ids all start with `session-`, so `id.slice(0, 8)` renders the
     * constant `"session-"` for every session - useless. Prefer a real label
     * (title, then the first id segment after the prefix), and always fall back
     * to something that actually distinguishes sessions.
     */
    function sessionLabel(session) {
      const id = session?.id === undefined ? '' : String(session.id)
      const title = typeof session?.title === 'string' ? session.title.trim() : ''
      const cwd = typeof session?.cwd === 'string' && session.cwd !== '' ? basename(session.cwd) : ''
      // Skip the constant `session-` prefix, then keep a short unique chunk.
      const tail = id.startsWith('session-') ? id.slice('session-'.length) : id
      const short = tail.length > 8 ? tail.slice(0, 8) : tail
      const label = title !== '' ? title : short
      if (cwd !== '' && label !== '') return cwd + ' · ' + label
      if (label !== '') return label
      return cwd
    }

    function track(session) {
      if (session === null || session === undefined) return
      const id = session === undefined || session.id === undefined ? '' : String(session.id)
      if (id === '') return
      const label = sessionLabel(session)
      if (label !== '') state.session = label
    }

    /**
     * The session controller, captured through a real injection.
     *
     * `ctx.sessionController` is a Cordis *service*: reading it without a
     * matching `inject` throws
     *   cannot get property "sessionController" without inject
     * which is exactly why the window's chat box used to fail. The pet plugin
     * itself only injects `webServer`, and we must not edit its bundle (our
     * patch is additive). So we ask for the service ourselves: `ctx.inject`
     * either hands us a child context that owns the service, or - on hosts that
     * do not provide it - simply never runs, leaving this undefined.
     */
    let promptFace
    try {
      if (typeof ctx?.inject === 'function') {
        ctx.inject(['sessionController'], (injected) => {
          const sc = injected?.sessionController
          if (sc !== undefined && typeof sc.prompt === 'function') {
            promptFace = sc
            log('prompt face ready: sessionController injected')
          }
          return () => {
            promptFace = undefined
          }
        })
      }
    } catch (error) {
      log('sessionController injection failed: ' + describe(error))
    }

    /** `userQuestions` 服务：窗口里直接回答问题要用它。 */
    let questionsFace
    try {
      if (typeof ctx?.inject === 'function') {
        ctx.inject(['userQuestions'], (injected) => {
          const face = injected?.userQuestions
          if (face !== undefined && typeof face.answer === 'function') {
            questionsFace = face
            log('questions face ready: userQuestions injected')
          }
          return () => {
            questionsFace = undefined
          }
        })
      }
    } catch (error) {
      log('userQuestions injection failed: ' + describe(error))
    }

    /**
     * 在窗口里直接回答 AI 的提问。
     *
     * `resolveAgent` 返回的是**联合体** `{agent}|{error}`（不是 agent 本身），
     * 所以必须先解包再传；官方 `userQuestions.answer(agent, callId, {answers})`
     * 的答案项形状是 `{id, selected: string[], custom?}`。
     * @param callId - 提问的 callId。
     * @param selected - 用户选的标签；空表示"自定义"，用 custom 兜底。
     * @param custom - 可选的自定义回答文本。
     */
    async function answerQuestion(callId, selected, custom) {
      const id = typeof callId === 'string' ? callId.trim() : ''
      if (id === '') return
      const sc = promptFace ?? ctx?.sessionController
      if (questionsFace === undefined) {
        notify('回答失败：宿主没有 userQuestions 服务')
        return
      }
      if (sc === undefined || typeof sc.resolveAgent !== 'function') {
        notify('回答失败：宿主没有会话入口')
        return
      }
      const target = trackedSessionId
      if (target === undefined) {
        notify('回答失败：还不知道是哪个会话')
        return
      }
      let agent
      try {
        const resolved = await sc.resolveAgent(target)
        // resolveAgent 回的是 { agent } | { error }，必须解包。
        if (resolved === null || resolved === undefined) throw new Error('resolveAgent returned nothing')
        if (resolved.error !== undefined) throw new Error(String(resolved.error?.message ?? resolved.error?.code ?? 'resolve failed'))
        agent = resolved.agent
        if (agent === undefined) throw new Error('resolveAgent returned no agent')
      } catch (error) {
        log('resolveAgent failed: ' + describe(error))
        notify('回答失败：' + describe(error))
        return
      }
      const picks = Array.isArray(selected) ? selected.filter((item) => typeof item === 'string' && item !== '') : []
      const customText = typeof custom === 'string' && custom.trim() !== '' ? custom.trim() : ''
      /*
       * 答案要按**问题 id**提交：`{answers:[{id,selected}]}` 里的 `id` 是
       * `questions[].id`（例如 "q1"），不是 tool callId —— 填 callId 会被官方
       * 校验拒掉（BAD_ANSWER）。窗口只回标签，所以这里用解析好的问题清单把标签
       * 映射回各自的问题 id。
       */
      const questions = Array.isArray(state.askQuestions) ? state.askQuestions : []
      const answers = []
      if (questions.length === 0) {
        // 参数认不出、没有清单：退化成单条，用 callId 兜底试一次。
        answers.push({ id, selected: picks, ...(customText === '' ? {} : { custom: customText }) })
      } else {
        for (let index = 0; index < questions.length; index++) {
          const question = questions[index]
          const allowed = Array.isArray(question.options) ? question.options : []
          const mine = picks.filter((label) => allowed.length === 0 || allowed.includes(label))
          const item = { id: String(question.id), selected: mine }
          if (customText !== '' && index === 0) item.custom = customText
          answers.push(item)
        }
      }
      try {
        const accepted = await questionsFace.answer(agent, id, { answers })
        log('answer submitted for ' + id + ': ' + String(accepted))
        state.ask = ''
        state.askCallId = ''
        state.askOptions = []
        state.phaseKey = 'thinking'
        state.phase = '已回答'
        state.line = '回答已提交，等 AI 继续…'
        notify(accepted === true ? '' : '回答已提交（等待 AI 接收）')
        push(true)
      } catch (error) {
        log('answer failed: ' + describe(error))
        notify('回答失败：' + describe(error))
      }
    }

    /**
     * 找出这次要发进哪个会话。
     *
     * 优先级：窗口自己跟踪的那个 → 最近活跃的一个 → **开一个新的**。
     * 最后那步就是「未选择工作区就开一个新对话」：以前这里直接放弃并提示
     * "先在主界面发一条消息"，于是切后台时根本发不出去。
     * @returns 会话 id，或 undefined（宿主没有会话入口）。
     */
    async function resolveTargetSession() {
      if (trackedSessionId !== undefined) return trackedSessionId
      const sc = promptFace ?? ctx?.sessionController
      if (sc === undefined) return undefined
      // 退一步：列出现有会话，挑最近更新的那个（不必先在主界面发过消息）。
      if (typeof sc.list === 'function') {
        try {
          const value = await sc.list({}, new AbortController().signal)
          const items = Array.isArray(value?.items) ? value.items : []
          const own = items.filter((item) => item?.origin !== 'subagent' && typeof item?.sessionId === 'string')
          if (own.length > 0) {
            own.sort((a, b) => Number(b?.updatedAt ?? 0) - Number(a?.updatedAt ?? 0))
            const pick = String(own[0].sessionId)
            trackedSessionId = pick
            log('target session: reused most recent ' + pick)
            return pick
          }
        } catch (error) {
          log('session list failed: ' + describe(error))
        }
      }
      // 一个都没有 → 开一个新的（这就是"未选择工作区就开新对话"）。
      if (typeof sc.create === 'function') {
        try {
          const created = await sc.create({})
          const id = created?.sessionId === undefined ? '' : String(created.sessionId)
          if (id !== '') {
            trackedSessionId = id
            state.session = sessionLabel({ id, title: '新对话' }) || id
            log('target session: created ' + id)
            return id
          }
        } catch (error) {
          log('session create failed: ' + describe(error))
        }
      }
      return undefined
    }

    /** Forward the window's chat box into the tracked session. */
    async function sendPrompt(text) {
      const content = typeof text === 'string' ? text.trim() : ''
      if (content === '') return
      const sessionId = await resolveTargetSession()
      if (sessionId === undefined) {
        log('prompt dropped: no session and could not create one')
        notify('发不出去：宿主没有可用的会话入口')
        return
      }
      const request = {
        requestId: requestIdOf(),
        sessionId,
        mode: 'queue',
        content: [{ type: 'text', text: content }],
      }
      const controller = new AbortController()
      let call
      try {
        const sc = promptFace ?? ctx?.sessionController
        if (sc !== undefined && typeof sc.prompt === 'function') call = sc.prompt(request, controller.signal)
        else if (ctx?.remote?.session !== undefined && typeof ctx.remote.session.prompt === 'function') {
          call = ctx.remote.session.prompt(request, controller.signal)
        } else {
          log('prompt failed: no sessionController/prompt face on the host context')
          notify('发送失败：宿主没有可用的会话入口')
          return
        }
      } catch (error) {
        log('prompt threw: ' + describe(error))
        notify('发送失败：' + describe(error))
        return
      }
      Promise.resolve(call).then(
        (result) => {
          log('prompt accepted for ' + sessionId + ': ' + JSON.stringify(result))
          notify('')
        },
        (error) => {
          log('prompt rejected: ' + describe(error))
          notify('发送失败：' + describe(error))
        },
      )
    }

    function handleLine(line) {
      let message
      try {
        message = JSON.parse(line)
      } catch {
        log('ignoring non-JSON line from window: ' + line.slice(0, 200))
        return
      }
      if (message === null || typeof message !== 'object') return
      switch (message.type) {
        case 'ready':
          log('window ready')
          push(true)
          persistState(now())
          break
        case 'prompt':
          sendPrompt(String(message.text ?? ''))
          break
        case 'answer':
          // 窗口里直接点选项回答问题（不用切回 DSH 主界面）。
          void answerQuestion(
            String(message.callId ?? '').trim() === '' ? state.askCallId : String(message.callId),
            Array.isArray(message.selected) ? message.selected : [],
            typeof message.custom === 'string' ? message.custom : '',
          )
          break
        case 'quit':
          stopped = true
          log('window asked to quit')
          break
        case 'log':
          log('window log: ' + String(message.message ?? ''))
          break
        case 'error':
          log('window error: ' + String(message.message ?? ''))
          break
        default:
          log('ignoring unknown window message: ' + String(message.type))
      }
    }

    function commandOf() {
      if (opts.command !== undefined) return { command: opts.command, args: opts.args ?? [] }
      const root = process.env.SystemRoot ?? 'C:\\Windows'
      return {
        command: join(root, 'System32', 'WindowsPowerShell', 'v1.0', 'powershell.exe'),
        args: [
          '-NoProfile',
          '-Sta',
          '-ExecutionPolicy',
          'Bypass',
          '-File',
          scriptPath,
          '-SpritePath',
          opts.spritePath ?? DEFAULT_SPRITE,
          '-AnimPath',
          opts.animPath ?? DEFAULT_ANIM,
          '-AvatarPath',
          opts.avatarPath ?? DEFAULT_AVATAR,
          '-LinesPath',
          opts.linesPath ?? DEFAULT_LINES,
          '-PositionPath',
          opts.positionPath ?? DEFAULT_POSITION,
          '-StatePath',
          statePath,
          '-HostPid',
          String(process.pid),
        ],
      }
    }

    /** Spawn the window process and wire the protocol. */
    function start() {
      const { command, args } = commandOf()
      log('spawning window: ' + command)
      const spawnImpl = typeof opts.spawn === 'function' ? opts.spawn : spawn
      child = spawnImpl(command, args, { stdio: ['pipe', 'pipe', 'pipe'], windowsHide: true })
      child.stdout.setEncoding('utf8')
      child.stderr.setEncoding('utf8')
      let buffer = ''
      child.stdout.on('data', (chunk) => {
        buffer += chunk
        let index = buffer.indexOf('\n')
        while (index >= 0) {
          const line = buffer.slice(0, index).trim()
          buffer = buffer.slice(index + 1)
          if (line !== '') handleLine(line)
          index = buffer.indexOf('\n')
        }
      })
      child.stderr.on('data', (chunk) => {
        const text = String(chunk).trim()
        if (text !== '') log('window stderr: ' + text.slice(0, 500))
      })
      child.on('error', (error) => log('spawn failed: ' + describe(error)))
      child.on('exit', (code, signal) => {
        log('window exited (code=' + String(code) + ', signal=' + String(signal) + ')')
        child = undefined
      })
    }

    /** Close the window and drop the child. */
    function stop() {
      if (stopped) return
      stopped = true
      clearTrailing()
      try {
        write({ type: 'quit' })
      } catch {
        /* the pipe may already be gone */
      }
      const dying = child
      child = undefined
      if (dying !== undefined) {
        setTimeout(() => {
          try {
            dying.kill()
          } catch {
            /* already gone */
          }
        }, 400).unref?.()
      }
    }

    // Session activity: durable vocabulary plus the live stream publication.
    ctx.effect(() => {
      const disposers = []
      /** 正在等回答的 callId（'' = 没有）。 */
      let askCallId = ''
      const onSession = (session, event) => {
        if (session?.id !== undefined) {
          trackedSessionId = String(session.id)
          track(session)
        }
        const type = String(event?.type ?? '')
        const data = event?.data

        // ① 抓住助手正文：窗口要能显示「AI 说了什么」，而不只是"正在写回复…"。
        if (type === 'assistant/message') {
          const text = clampReply(assistantTextOf(data?.message?.content))
          if (text !== '') state.reply = text
        }

        // ② 提问检测：本机跑的是 legacy 模式，userQuestions 投影恒空，
        //    所以直接折叠 tool/call + tool/result（与官方 projection.ts 同思路）。
        if (type === 'tool/call' && String(data?.name ?? '') === 'ask_user_question') {
          askCallId = String(data?.callId ?? '')
          const ask = parseAsk(data?.arguments)
          state.askCallId = askCallId
          state.ask = ask === undefined ? '（有个问题要你回答，去 DSH 里回答）' : ask.text
          state.askOptions = ask === undefined ? [] : ask.options
          // 答案必须按**问题 id**提交，所以把 id 也带上（窗口回答案时用）。
          state.askQuestions = ask === undefined ? [] : ask.questions
          state.phaseKey = 'waiting'
          state.phase = '等你回答'
          state.line = 'AI 在等你回答，看上面的问题'
          push(true)
          persistState(now())
          return
        }
        if (type === 'tool/result' && askCallId !== '') {
          const resultCallId = String(data?.message?.toolCallId ?? data?.callId ?? '')
          if (resultCallId === '' || resultCallId === askCallId) {
            askCallId = ''
            state.askCallId = ''
            state.ask = ''
            state.askOptions = []
            state.askQuestions = []
          }
        }
        // 回合结束还没等到 result 的提问不该一直挂着。
        if (type === 'turn/end' && askCallId !== '') {
          askCallId = ''
          state.askCallId = ''
          state.ask = ''
          state.askOptions = []
        }

        const next = projectSessionEvent(event)
        if (next === undefined) {
          // 事件本身不需要改阶段，但提问状态变了就要推一次。
          if (type === 'tool/result' || type === 'turn/end') push(true)
          return
        }
        if (type === 'turn/end' && String(data?.reason?.kind ?? '') === 'completed') {
          recordTurnCompletion()
        }
        // 有提问挂着时，别让普通阶段文案盖掉"等你回答"。
        if (state.ask !== '' && type !== 'turn/start') {
          push(String(event?.type) === 'turn/end')
          return
        }
        state.phaseKey = next.key
        state.phase = next.phase
        state.line = next.line
        if (state.notice !== '' && type === 'turn/start') state.notice = ''
        push(String(event?.type) === 'turn/end')
      }
      const onStream = ({ agent, frame }) => {
        if (agent?.session?.id !== undefined) {
          trackedSessionId = String(agent.session.id)
          track(agent.session)
        }
        const next = projectStreamFrame(frame)
        if (next === undefined) return
        state.phaseKey = next.key
        state.phase = next.phase
        state.line = next.line
        push(false)
      }
      const onDisposed = (session) => {
        if (session?.id === undefined || trackedSessionId !== String(session.id)) return
        trackedSessionId = undefined
        state.session = ''
        state.phaseKey = 'idle'
        state.phase = '空闲'
        state.line = '会话已关闭'
        push(true)
      }
      try {
        disposers.push(ctx.on('session/event', onSession))
        disposers.push(ctx.on('agent/assistant-stream', onStream))
        disposers.push(ctx.on('session/disposed', onDisposed))
      } catch (error) {
        log('event wiring failed: ' + describe(error))
      }
      return () => {
        for (const dispose of disposers) {
          try {
            dispose()
          } catch {
            /* disposal must not throw */
          }
        }
      }
    }, 'float-pet: session activity')

    // The window process itself.
    ctx.effect(() => {
      start()
      return () => stop()
    }, 'float-pet: desktop window')

    return handle
  } catch (error) {
    log('install failed: ' + describe(error))
    return undefined
  }
}

/** Read the persisted state (used by standalone launchers and tests). */
export function readFloatPetState(statePath = DEFAULT_STATE) {
  try {
    return JSON.parse(readFileSync(statePath, 'utf8'))
  } catch {
    return undefined
  }
}

/**
 * Read the persisted affinity. Missing or unreadable file, and any value the
 * document carries that is not a usable count, all read as "no points yet" —
 * the level is always recomputed from the turn count so a hand-edited file
 * cannot desync the two.
 * @param affinityPath - defaults to `~/.dsh/float-pet/affinity.json`.
 * @returns `{turns, level, updatedAt}`; `updatedAt` is '' when unknown.
 */
export function readFloatPetAffinity(affinityPath = DEFAULT_AFFINITY) {
  const empty = { turns: 0, level: 0, updatedAt: '' }
  let raw
  try {
    raw = JSON.parse(readFileSync(affinityPath, 'utf8'))
  } catch {
    return empty
  }
  if (raw === null || typeof raw !== 'object') return empty
  const turns = Number.isFinite(Number(raw.turns))
    ? Math.min(AFFINITY_MAX, Math.max(0, Math.floor(Number(raw.turns))))
    : 0
  return {
    turns,
    level: affinityLevelOf(turns),
    updatedAt: typeof raw.updatedAt === 'string' ? raw.updatedAt : '',
  }
}

/** One-line error description. */
function describe(error) {
  if (error === null || error === undefined) return 'unknown error'
  if (error instanceof Error) return error.message
  return String(error)
}

/** A request id without depending on a browser crypto global. */
function requestIdOf() {
  try {
    if (globalThis.crypto?.randomUUID !== undefined) return globalThis.crypto.randomUUID()
  } catch {
    /* fall through to the time-based id */
  }
  return 'float-pet-' + Date.now().toString(36) + '-' + Math.random().toString(36).slice(2, 10)
}

export default installFloatPet
