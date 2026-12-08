/**
 * AdminServer / AdminClient — 托盘进程本地管理通道
 *
 * 问题背景：主进程在窗口关闭（隐藏）状态下通过 startAbility 向 TrayAbility
 * 发送 action 命令会被系统后台启动限制拦截，命令无法送达，造成
 * 「托盘菜单显示已关闭但服务实际在跑、偏好未写入」的假象。
 *
 * 方案：TrayAbility 进程常驻一个仅监听 127.0.0.1:18766 的迷你 HTTP 服务，
 * 主进程（任何状态）通过本地 HTTP POST 下发命令，不依赖 startAbility。
 *
 * 协议：
 * - POST /admin  body {"cmd":"..."}，header X-Admin-Token 必须匹配 → {"ok":...}
 * - GET  /status                                    → {"mcp":bool}；最近一次启动失败且之后没有
 *                                                    启动成功时另带 "failed":true
 *
 * 认证：启动时 initToken(filesDir) 生成/读取随机 token（应用沙箱内
 * admin_token 文件，本应用两进程共享、第三方进程不可见），POST /admin
 * 必须 header 携带——裸 TCP 客户端（本机任意进程）无 token 一律拒绝
 * （无认证通道可抢先批准确认/关停服务）。
 */
import { socket } from '@kit.NetworkKit';
import { http } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { ServicePorts } from './ServicePorts';

type Conn = socket.TCPSocketConnection;

const TAG = 'AdminServer';

/** 托盘进程侧：命令回调（返回 JSON 响应体） */
export interface AdminHandler {
  onCommand(cmd: string): string;
}

export class AdminServer {

  private server: socket.TCPSocketServer | null = null;
  private readonly port: number;
  private readonly handler: AdminHandler;
  private running: boolean = false;
  /** 通道认证 token：托盘进程首次启动生成并落沙箱文件，本应用两进程共享 */
  private static token: string = '';

  constructor(port: number, handler: AdminHandler) {
    this.port = port;
    this.handler = handler;
  }

  /** 生成/读取通道 token（幂等：文件已存在直接读取） */
  static initToken(filesDir: string): void {
    const path: string = `${filesDir}/admin_token`;
    try {
      const existing: string = fs.readTextSync(path).trim();
      if (existing !== '') {
        AdminServer.token = existing;
        return;
      }
    } catch (_) {
    }
    try {
      const t: string = util.generateRandomUUID(true);
      const f = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY);
      fs.writeSync(f.fd, t);
      fs.closeSync(f.fd);
      AdminServer.token = t;
      hilog.info(0x0000, TAG, 'admin token generated');
    } catch (e) {
      hilog.error(0x0000, TAG, 'admin token init failed: %{public}s', `${e}`);
    }
  }

  start(): void {
    if (this.running) { return; }
    try {
      this.server = socket.constructTCPSocketServerInstance();
      this.server.listen({ address: '127.0.0.1', port: this.port, family: 1 }).then(() => {
        hilog.info(0x0000, TAG, 'Admin channel listening on 127.0.0.1:%{public}d', this.port);
        this.server?.on('connect', (conn: Conn) => {
          this.handleClient(conn);
        });
        this.server?.on('error', (err: Error) => {
          hilog.error(0x0000, TAG, 'Admin server error: %{public}s', `${err}`);
        });
      }).catch((e: object) => {
        hilog.error(0x0000, TAG, 'Admin listen failed: %{public}s', `${e}`);
      });
      this.running = true;
    } catch (e) {
      hilog.error(0x0000, TAG, 'Admin start failed: %{public}s', `${e}`);
    }
  }

  stop(): void {
    if (this.server !== null) {
      this.server.close().catch(() => {});
      this.server = null;
    }
    this.running = false;
  }

  private handleClient(conn: Conn): void {
    // 请求按字节累积、收齐后整体按 UTF-8 解码：把每个字节当成一个字符拼字符串的话，请求体里的
    // 中文会被拆坏，分片到达时多字节字符还会在片边界被切开
    let chunks: Uint8Array[] = [];
    let total: number = 0;
    // 请求头只在收齐那一刻解析一次，记下结束位置和请求体应有的字节数；之后每来一片只比字节数，
    // 收齐才拼接。每个分片都把已收字节整体拼接、从头找请求头结束符的话，对端逐字节灌请求时
    // 是平方级的工作量，占着托盘进程
    let bodyStart: number = -1;
    let head: AdminRequest | null = null;
    // 已收字节的最后 3 个字节：找请求头结束符时接在新分片前面（结束符 \r\n\r\n 可能跨三个分片）
    let tail: Uint8Array = new Uint8Array(0);
    conn.on('message', (info: socket.SocketMessageInfo) => {
      // 留一份拷贝：框架若复用这块缓冲区，攒下的字节会被后来到达的覆盖
      const part: Uint8Array = new Uint8Array(info.message.slice(0));
      chunks.push(part);
      total += part.length;
      if (total > 65536) { conn.close().catch(() => {}); return; }
      if (bodyStart < 0) {
        // 结束符只可能落在"已收字节的最后 3 个字节 + 这一片"里：更早的字节里已经找过
        const win: Uint8Array = AdminServer.join(tail, part);
        const at: number = AdminServer.headerEnd(win);
        if (at < 0) {
          tail = AdminServer.lastBytes(win, 3);
          return;
        }
        bodyStart = total - win.length + at;
        head = AdminServer.parseHeader(AdminServer.concat(chunks, total).subarray(0, bodyStart - 4));
      }
      if (head === null) {
        // 请求行残缺：这次请求处理不了，直接断开——否则连接一直开着，客户端要等到读超时
        // （1.5 秒）才知道
        conn.close().catch(() => {});
        return;
      }
      const parsed: AdminRequest = head;
      if (total - bodyStart < parsed.contentLength) { return; }
      const req: AdminRequest = AdminServer.withBody(parsed, AdminServer.concat(chunks, total), bodyStart);
      chunks = [];
      total = 0;
      bodyStart = -1;
      head = null;
      tail = new Uint8Array(0);
      // 来源校验（否则任意网页 {"cmd":"exit"} 都能杀托盘/停 MCP）
      if (req.origin !== '' || (req.host !== '' && req.host !== `127.0.0.1:${this.port}` && req.host !== `localhost:${this.port}`)) {
        conn.close().catch(() => {});
        return;
      }
      const body: string = this.route(req);
      // 响应按 UTF-8 发送，Content-Length 是字节数。每个字符只发低 8 位、长度按字符数算的话，
      // 回执里的中文到对面全是乱码（确认窗口点"同意 / 拒绝"后弹出的结果提示、卸载回执……）
      const bodyBytes: number = new util.TextEncoder().encodeInto(body).length;
      const resp: string = 'HTTP/1.1 200 OK\r\n' +
        'Content-Type: application/json; charset=utf-8\r\n' +
        'Content-Length: ' + bodyBytes + '\r\n' +
        'Connection: close\r\n\r\n' + body;
      // P2：close 必须等 send 完成——两者并发时 close 可抢先（尤其响应较大或
      // 系统繁忙时），客户端表现为 RemoteDisconnected（连续快请求下高频复现）
      conn.send({ data: AdminServer.encode(resp) }).then(() => {
        return conn.close();
      }).catch(() => {
        conn.close().catch(() => { });
      });
    });
    conn.on('close', () => {});
    conn.on('error', () => {});
  }

  private route(req: AdminRequest): string {
    if (req.method === 'GET' && req.path === '/status') {
      return this.handler.onCommand('status');
    }
    if (req.method === 'POST' && (req.path === '/admin' || req.path === '/')) {
      // 命令通道认证（token 存应用沙箱，第三方进程不可读）——无认证通道可
      // 抢先批准确认操作/关停服务
      if (AdminServer.token === '' || req.token !== AdminServer.token) {
        hilog.error(0x0000, TAG, 'admin cmd rejected: bad token');
        return '{"ok":false,"error":"unauthorized"}';
      }
      return this.handler.onCommand(AdminServer.extractCmd(req.body));
    }
    return '{"ok":false,"error":"not found"}';
  }

  private static extractCmd(body: string): string {
    try {
      const obj: Record<string, Object> = JSON.parse(body) as Record<string, Object>;
      const cmd: Object | undefined = obj['cmd'];
      if (typeof cmd === 'string') {
        return cmd as string;
      }
    } catch (_) {
    }
    return '';
  }

  /** 请求头结束位置（空行 \r\n\r\n 之后第一个字节的下标），请求头没收完返回 -1。按字节找：
   *  解码后的字符下标与字节下标在请求头含非 ASCII 字节时对不上 */
  private static headerEnd(data: Uint8Array): number {
    for (let i = 0; i + 3 < data.length; i++) {
      if (data[i] === 13 && data[i + 1] === 10 && data[i + 2] === 13 && data[i + 3] === 10) {
        return i + 4;
      }
    }
    return -1;
  }

  /** 两段字节接成一段：找请求头结束符用的窗口 = 已收字节的最后 3 个字节 + 新到的分片
   *  （结束符 \r\n\r\n 可能跨三个分片；更早的字节里已经找过） */
  private static join(a: Uint8Array, b: Uint8Array): Uint8Array {
    const out: Uint8Array = new Uint8Array(a.length + b.length);
    out.set(a, 0);
    out.set(b, a.length);
    return out;
  }

  /** 最后 n 个字节的拷贝（不足 n 个就是整段的拷贝）。窗口是临时对象，留下的这截不能还指着它 */
  private static lastBytes(data: Uint8Array, n: number): Uint8Array {
    if (data.length <= n) {
      return data.slice(0);
    }
    return data.slice(data.length - n);
  }

  /** 解析请求头字节（不含结束空行）。请求行残缺返回 null */
  private static parseHeader(head: Uint8Array): AdminRequest | null {
    const lines: string[] = AdminServer.decode(head).split('\r\n');
    const requestLine: string[] = lines[0].split(' ');
    if (requestLine.length < 2) { return null; }
    let contentLength: number = 0;
    let origin: string = '';
    let host: string = '';
    let token: string = '';
    for (let i = 1; i < lines.length; i++) {
      const kv: string[] = lines[i].split(':');
      const key: string = kv[0].trim().toLowerCase();
      if (kv.length === 2 && key === 'content-length') {
        const n: number = parseInt(kv[1].trim());
        // 负数按 0 处理（否则"请求体是否收齐"的比较恒成立、取出空请求体）
        if (!Number.isNaN(n) && n > 0) { contentLength = n; }
      } else if (kv.length >= 2 && key === 'origin') {
        origin = lines[i].substring(lines[i].indexOf(':') + 1).trim();
      } else if (kv.length >= 2 && key === 'host') {
        host = lines[i].substring(lines[i].indexOf(':') + 1).trim();
      } else if (kv.length >= 2 && key === 'x-admin-token') {
        token = lines[i].substring(lines[i].indexOf(':') + 1).trim();
      }
    }
    return { method: requestLine[0], path: requestLine[1], body: '', origin: origin, host: host,
      token: token, contentLength: contentLength };
  }

  /** 请求头已解析的请求补上请求体：请求体按字节切出来再解码（含中文时字符数小于字节数）。
   *  客户端多发了字节时只取 Content-Length 指定的那一段（截在多字节字符中间会出替换符） */
  private static withBody(head: AdminRequest, data: Uint8Array, bodyStart: number): AdminRequest {
    const body: string = AdminServer.decode(data.subarray(bodyStart, bodyStart + head.contentLength));
    return { method: head.method, path: head.path, body: body, origin: head.origin, host: head.host,
      token: head.token, contentLength: head.contentLength };
  }

  /** 多片收到的字节拼成一段 */
  private static concat(chunks: Uint8Array[], total: number): Uint8Array {
    const out: Uint8Array = new Uint8Array(total);
    let off: number = 0;
    for (const c of chunks) {
      out.set(c, off);
      off += c.length;
    }
    return out;
  }

  /** UTF-8 字节 → 字符串（与 encode 相对，收发两端按同一种编码） */
  private static decode(data: Uint8Array): string {
    return util.TextDecoder.create('utf-8', { fatal: false }).decodeToString(data);
  }

  /** 字符串 → UTF-8 字节。每个字符只取低 8 位的话，中文到对面全是乱码 */
  private static encode(text: string): ArrayBuffer {
    const bytes: Uint8Array = new util.TextEncoder().encodeInto(text);
    return bytes.buffer as ArrayBuffer;
  }
}

interface AdminRequest {
  method: string;
  path: string;
  body: string;
  origin: string;
  host: string;
  token: string;
  /** 请求头声明的请求体字节数（请求头解析出来时请求体还没拼接） */
  contentLength: number;
}

/** 管理通道一次请求的结果（AdminClient.postDetail）。
 *  failure：'' = 对端受理并回了响应；
 *  'conn' = 连接没建立起来，请求没有送达——对端不可能执行过这条命令；
 *  'read' = 请求已发出，但没能完整收到响应（读超时、连接中断等）——托盘是先执行完命令再回响应
 *            （AdminServer.handleClient），这时命令可能已经执行；
 *  'status' = 对端回了非 200 的状态码，没有可用的响应体 */
export class AdminReply {
  text: string = '';      // 响应体文本（要响应体的调用）；没收到响应体为空串
  failure: string = '';   // 见类注释
  code: number = 0;       // 失败时的错误码：HTTP 栈报错的 BusinessError.code，或对端响应的状态码
}

/**
 * 主进程侧：向托盘进程管理通道发送命令。
 * 返回是否送达（false = 托盘进程未运行或不可达）。
 */
export class AdminClient {

  private static readonly URL: string = `http://127.0.0.1:${ServicePorts.ADMIN}/admin`;
  /** 通道 token（应用沙箱 admin_token 文件，与 AdminServer 共享）——
   *  setTokenDir 由宿主进程 onCreate 注入 filesDir 后懒加载读取 */
  private static tokenDir: string = '';
  private static tokenCache: string = '';
  private static tokenLoaded: boolean = false;

  static setTokenDir(filesDir: string): void {
    AdminClient.tokenDir = filesDir;
    AdminClient.tokenLoaded = false;
  }

  private static token(): string {
    if (!AdminClient.tokenLoaded) {
      try {
        AdminClient.tokenCache = fs.readTextSync(`${AdminClient.tokenDir}/admin_token`).trim();
      } catch (_) {
        AdminClient.tokenCache = '';
      }
      AdminClient.tokenLoaded = true;
    }
    return AdminClient.tokenCache;
  }

  /** 这次报错能否断定"请求没有送达"：只有主机名解析不了（2300006）、连不上对端（2300007）能断定。
   *  超时（2300028）分不清是连接阶段超时，还是请求送达之后等响应超时——后一种情况托盘可能已经
   *  执行完命令，只能归入"结果未知" */
  private static notDelivered(code: number): boolean {
    return code === 2300006 || code === 2300007;
  }

  /** 报错对象里的错误码；取不到（不是数字，或对象本身缺失）按 0（归入"结果未知"） */
  private static errorCode(e: BusinessError): number {
    try {
      const code: number = e.code;
      return typeof code === 'number' ? code : 0;
    } catch (_) {
      return 0;
    }
  }

  private static send(cmd: string, wantBody: boolean): Promise<AdminReply> {
    return new Promise<AdminReply>((resolve) => {
      const rep: AdminReply = new AdminReply();
      try {
        const client: http.HttpRequest = http.createHttp();
        client.request(AdminClient.URL, {
          method: http.RequestMethod.POST,
          header: {
            'Content-Type': 'application/json',
            'X-Admin-Token': AdminClient.token(),
          } as Record<string, string>,
          extraData: JSON.stringify({ 'cmd': cmd }) as string,
          connectTimeout: 1500,
          readTimeout: 1500,
        }).then((resp: http.HttpResponse) => {
          client.destroy();
          if (resp.responseCode !== 200) {
            rep.failure = 'status';
            rep.code = resp.responseCode;
            resolve(rep);
            return;
          }
          rep.text = wantBody ? `${resp.result ?? ''}` : 'OK';
          resolve(rep);
        }).catch((e: BusinessError) => {
          client.destroy();
          const code: number = AdminClient.errorCode(e);
          rep.failure = AdminClient.notDelivered(code) ? 'conn' : 'read';
          rep.code = code;
          resolve(rep);
        });
      } catch (_) {
        // 请求还没发出去就抛了（创建客户端失败等）
        rep.failure = 'conn';
        resolve(rep);
      }
    });
  }

  private static request(cmd: string, wantBody: boolean): Promise<string> {
    return AdminClient.send(cmd, wantBody).then((r: AdminReply) => r.failure === '' ? r.text : '');
  }

  static post(cmd: string): Promise<boolean> {
    return AdminClient.request(cmd, false).then((r: string) => r !== '');
  }

  /** post 且返回响应体文本（{"ok":..,"result":".."} 原文；失败返回空串）——
   *  确认回传等需要把真实结果透出给 UI 的调用用这个（post 只给布尔会谎报） */
  static postText(cmd: string): Promise<string> {
    return AdminClient.request(cmd, true);
  }

  /** post 并带回送达情况：确认回传要区分"请求没送到"和"送到了但没等到响应"——
   *  后一种情况托盘可能已经执行了命令，提示语不能说"未执行" */
  static postDetail(cmd: string): Promise<AdminReply> {
    return AdminClient.send(cmd, true);
  }
}
