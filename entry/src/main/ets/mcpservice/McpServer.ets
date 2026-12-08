/**
 * MCP Server — HTTP/JSON-RPC 服务器（Streamable HTTP 模式）
 */
import { socket } from '@kit.NetworkKit';
import { http } from '@kit.NetworkKit';
import { bundleManager } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { McpToolRegistry, McpToolDef, McpToolResult } from './McpToolRegistry';

type Conn = socket.TCPSocketConnection;

interface HttpParsed {
  method: string;
  path: string;
  body: string;
  origin: string;      // 请求头 Origin（浏览器指纹——MCP 客户端不发）
  host: string;        // 请求头 Host（DNS rebinding 防线）
  contentType: string; // 请求头 Content-Type
  contentLength: number; // 请求头声明的请求体字节数（请求头解析出来时请求体还没拼接）
}

export class McpServer {
  private server: socket.TCPSocketServer | null = null;
  private port: number;
  private running: boolean = false;
  /** 启动代次：stop() 之后才返回的监听结果属于已经作废的那一次，不再据此改状态 */
  private gen: number = 0;
  /** 各连接上尚未完成的响应发送数（全部完成后才关连接，见 sendHttp） */
  private static sending: Map<Conn, number> = new Map<Conn, number>();
  /** 应用自身的版本号（从包信息里取，见 loadVersion）；健康检查和 initialize 的 serverInfo 里报告它 */
  private static appVersion: string = '';

  constructor(port: number) {
    this.port = port;
    McpServer.loadVersion();
  }

  /** 取应用版本号。健康检查和 initialize 里报告的版本号不能写死：写死的话，应用升级之后
   *  报告的版本就不对了。取不到时保持空串，报告为 unknown */
  private static loadVersion(): void {
    if (McpServer.appVersion !== '') {
      return;
    }
    try {
      bundleManager.getBundleInfoForSelf(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT)
        .then((info: bundleManager.BundleInfo) => {
          if (typeof info.versionName === 'string' && info.versionName.trim() !== '') {
            McpServer.appVersion = info.versionName.trim();
          }
        })
        .catch((_e: object) => {
        });
    } catch (_) {
    }
  }

  private static version(): string {
    return McpServer.appVersion !== '' ? McpServer.appVersion : 'unknown';
  }

  isRunning(): boolean {
    return this.running;
  }

  /** 启动监听。监听是异步的，结果经 onResult 回调：监听成功、并且健康检查确认端口上应答的是
   *  本服务，running 才为 true；端口被占用等原因失败时 running 保持 false，服务实例收回。
   *  不在 listen 成功后立刻按"运行中"记：那样端口被占用时界面会显示运行中，
   *  服务其实没有起来。
   *  已在运行时直接回调成功；启动过程中又收到 stop 时回调失败（"已取消"） */
  start(onResult?: (ok: boolean, reason: string) => void): void {
    if (this.running) {
      if (onResult !== undefined) { onResult(true, ''); }
      return;
    }
    if (this.server === null) {
      try {
        this.server = socket.constructTCPSocketServerInstance();
      } catch (e) {
        const reason: string = `创建套接字失败：${JSON.stringify(e) ?? ''}`;
        console.error(`[MCP] Start failed: ${reason}`);
        if (onResult !== undefined) { onResult(false, reason); }
        return;
      }
    }
    const srv: socket.TCPSocketServer = this.server;
    const myGen: number = ++this.gen;
    srv.listen({ address: '127.0.0.1', port: this.port, family: 1 }).then(() => {
      if (myGen !== this.gen) {
        // 监听完成之前收到 stop：这个套接字已经没人要了
        try { srv.close().catch(() => {}); } catch (_) {
        }
        if (onResult !== undefined) { onResult(false, '启动已取消'); }
        return;
      }
      console.info(`[MCP] HTTP Server listening on http://127.0.0.1:${this.port}/mcp`);
      srv.on('connect', (conn: Conn) => {
        this.handleClient(conn);
      });
      srv.on('error', (err: Error) => {
        console.error(`[MCP] Server error: ${err}`);
      });
      // 监听成功不代表这个端口归本服务：另一个进程已经在监听同一端口时，
      // listen() 仍然成功返回，随后界面显示运行中，客户端却连不上（连接超时）。
      // 所以启动之后再从本进程访问一次健康检查接口，应答的不是本服务就按启动失败处理
      this.verifySelf((ok: boolean) => {
        if (myGen !== this.gen) {
          // 检查期间收到 stop：这个套接字已经没人要了
          try { srv.close().catch(() => {}); } catch (_) {
          }
          if (onResult !== undefined) { onResult(false, '启动已取消'); }
          return;
        }
        if (!ok) {
          const reason: string = `端口 ${this.port} 被其他程序占用（健康检查没有收到本服务的应答）`;
          console.error(`[MCP] Start failed: ${reason}`);
          try { srv.close().catch(() => {}); } catch (_) {
          }
          if (this.server === srv) {
            this.server = null;
          }
          this.running = false;
          if (onResult !== undefined) { onResult(false, reason); }
          return;
        }
        this.running = true;
        if (onResult !== undefined) { onResult(true, ''); }
      });
    }).catch((e: object) => {
      const reason: string = `端口 ${this.port} 监听失败（可能已被占用）：${JSON.stringify(e) ?? ''}`;
      console.error(`[MCP] Listen failed: ${reason}`);
      if (this.server === srv) {
        this.server = null;
      }
      this.running = false;
      if (onResult !== undefined) { onResult(false, reason); }
    });
  }

  /** 监听成功之后从本进程访问一次健康检查接口（GET /health），确认这个端口上应答的是本服务。
   *  最多试 3 次，有一次应答就算通过；每次的连接和读取各限时 1.5 秒 */
  private verifySelf(done: (ok: boolean) => void): void {
    let tries: number = 0;
    const attempt = (): void => {
      tries++;
      McpServer.probeHealth(this.port).then((ok: boolean) => {
        if (ok || tries >= 3) {
          done(ok);
          return;
        }
        setTimeout(attempt, 500);
      });
    };
    attempt();
  }

  private static probeHealth(port: number): Promise<boolean> {
    return new Promise<boolean>((resolve) => {
      try {
        const client: http.HttpRequest = http.createHttp();
        client.request(`http://127.0.0.1:${port}/health`, {
          method: http.RequestMethod.GET,
          connectTimeout: 1500,
          readTimeout: 1500,
        }).then((resp: http.HttpResponse) => {
          client.destroy();
          const body: string = `${resp.result ?? ''}`;
          resolve(resp.responseCode === 200 && body.indexOf('DevBox MCP') >= 0);
        }).catch((_e: object) => {
          client.destroy();
          resolve(false);
        });
      } catch (_) {
        resolve(false);
      }
    });
  }

  stop(): void {
    this.gen++;
    if (this.server !== null) {
      this.server.close().catch(() => {});
      this.server = null;
    }
    this.running = false;
  }

  private handleClient(conn: Conn): void {
    // 请求按字节累积、收齐后整体按 UTF-8 解码（与管理通道 AdminServer 同一做法）。
    // 把每个字节当成一个字符拼字符串是不行的：请求体里的中文参数（搜索词、带中文的说明）到这里
    // 已经是乱码，分片边界上的多字节字符还会被切开。请求头结束符按字节找，只在收齐那一刻解析一次
    let chunks: Uint8Array[] = [];
    let total: number = 0;
    // 请求头结束符之后第一个字节的下标；-1 = 请求头还没收齐
    let bodyStart: number = -1;
    let head: HttpParsed | null = null;
    // 已收字节的最后 3 个字节：找请求头结束符时接在新分片前面（结束符 \r\n\r\n 可能跨分片）
    let tail: Uint8Array = new Uint8Array(0);
    const reset = (): void => {
      chunks = [];
      total = 0;
      bodyStart = -1;
      head = null;
      tail = new Uint8Array(0);
    };
    const closeConn = (): void => {
      reset();
      conn.close().catch(() => {});
    };
    // 一片新到的字节（或同一片里紧跟着上一个请求之后的部分）并入当前请求；收齐一个请求就处理一个
    const feed = (first: Uint8Array): void => {
      let part: Uint8Array = first;
      while (part.length > 0) {
        chunks.push(part);
        total += part.length;
        if (total > 65536) {
          // 64KB 上限防 DoS
          closeConn();
          return;
        }
        if (bodyStart < 0) {
          // 结束符只可能落在"已收字节的最后 3 个字节 + 这一片"里：更早的字节里已经找过
          const win: Uint8Array = McpServer.join(tail, part);
          const at: number = McpServer.headerEnd(win);
          if (at < 0) {
            tail = McpServer.lastBytes(win, 3);
            return;
          }
          bodyStart = total - win.length + at;
          head = McpServer.parseHead(McpServer.concat(chunks, total).subarray(0, bodyStart - 4));
          if (head === null) {
            // 请求行残缺：这个连接上后面的数据没法再按请求解析，断开（否则下一片会在空头上取请求体长度）
            closeConn();
            return;
          }
          if (head.contentLength > 65536 - bodyStart) {
            // 声明的请求体超过上限：等不到收齐，直接断开
            closeConn();
            return;
          }
        }
        if (total - bodyStart < head!.contentLength) { return; }
        const all: Uint8Array = McpServer.concat(chunks, total);
        // 请求体按字节切出来再整体解码（含中文时字符数小于字节数）
        const parsed: HttpParsed = McpServer.withBody(head!,
          McpServer.decode(all.subarray(bodyStart, bodyStart + head!.contentLength)));
        // 同一片里紧跟着下一个请求的字节：留给下一个请求（客户端连发两个请求时不能丢）
        const rest: Uint8Array = all.subarray(bodyStart + head!.contentLength).slice(0);
        reset();
        this.routeRequest(conn, parsed);
        part = rest;
      }
    };
    conn.on('message', (info: socket.SocketMessageInfo) => {
      // 留一份拷贝：框架若复用这块缓冲区，攒下的字节会被后来到达的覆盖
      feed(new Uint8Array(info.message.slice(0)));
    });

    conn.on('close', () => {
      // 对端已经断开：这个连接上的响应发不出去了，在途计数直接清掉
      // （send 的 Promise 若不结算，条目会一直留在表里——长期驻留的托盘进程里只增不减）
      McpServer.sending.delete(conn);
    });
    conn.on('error', () => {});
  }

  /** 请求头结束位置（空行 \r\n\r\n 之后第一个字节的下标），请求头没收完返回 -1。按字节找 */
  private static headerEnd(data: Uint8Array): number {
    for (let i = 0; i + 3 < data.length; i++) {
      if (data[i] === 13 && data[i + 1] === 10 && data[i + 2] === 13 && data[i + 3] === 10) {
        return i + 4;
      }
    }
    return -1;
  }

  /** 两段字节接成一段：找请求头结束符用的窗口 = 已收字节的最后 3 个字节 + 新到的分片 */
  private static join(a: Uint8Array, b: Uint8Array): Uint8Array {
    const out: Uint8Array = new Uint8Array(a.length + b.length);
    out.set(a, 0);
    out.set(b, a.length);
    return out;
  }

  /** 最后 n 个字节的拷贝（不足 n 个就是整段的拷贝） */
  private static lastBytes(data: Uint8Array, n: number): Uint8Array {
    if (data.length <= n) {
      return data.slice(0);
    }
    return data.slice(data.length - n);
  }

  /** 多片收到的字节拼成一段 */
  private static concat(chunks: Uint8Array[], total: number): Uint8Array {
    const out: Uint8Array = new Uint8Array(total);
    let off: number = 0;
    for (let i = 0; i < chunks.length; i++) {
      out.set(chunks[i], off);
      off += chunks[i].length;
    }
    return out;
  }

  /** UTF-8 字节 → 字符串（收发两端按同一种编码；非法字节按替换符处理，不抛异常） */
  private static decode(data: Uint8Array): string {
    return util.TextDecoder.create('utf-8', { fatal: false }).decodeToString(data);
  }

  /** 解析请求头（不含结束空行）：方法、路径、来源相关的几个头与请求体字节数。请求行残缺返回 null */
  private static parseHead(head: Uint8Array): HttpParsed | null {
    const lines: string[] = McpServer.decode(head).split('\r\n');
    const requestLine: string[] = lines[0].split(' ');
    if (requestLine.length < 2) { return null; }
    let contentLength: number = 0;
    let origin: string = '';
    let host: string = '';
    let contentType: string = '';
    for (let i = 1; i < lines.length; i++) {
      const lower: string = lines[i].toLowerCase();
      if (lower.startsWith('content-length:')) {
        const n: number = parseInt(lower.substring(15).trim());
        // 负数 / 非数字按 0 处理（否则"请求体是否收齐"的比较恒成立、取出空请求体）
        if (!Number.isNaN(n) && n > 0) { contentLength = n; }
      } else if (lower.startsWith('origin:')) {
        origin = lines[i].substring(7).trim();
      } else if (lower.startsWith('host:')) {
        host = lines[i].substring(5).trim();
      } else if (lower.startsWith('content-type:')) {
        contentType = lines[i].substring(13).trim();
      }
    }
    const parsed: HttpParsed = {
      method: requestLine[0], path: requestLine[1], body: '', origin: origin, host: host,
      contentType: contentType, contentLength: contentLength,
    };
    return parsed;
  }

  /** 请求头已解析的请求补上请求体 */
  private static withBody(head: HttpParsed, body: string): HttpParsed {
    const parsed: HttpParsed = {
      method: head.method, path: head.path, body: body, origin: head.origin, host: head.host,
      contentType: head.contentType, contentLength: head.contentLength,
    };
    return parsed;
  }

  /** HTTP 路由 */
  private routeRequest(conn: Conn, req: HttpParsed): void {
    // ── 来源校验（任意网页 fetch → pip_install 任意源 = RCE）──
    // ①带 Origin 头的一律拒绝：MCP 客户端（非浏览器）从不发 Origin；浏览器（含 file://
    //   本地页 Origin=null、普通网页）必发——ACAO:null 恰好会放行这两类最危险来源
    if (req.origin !== '') {
      this.sendJson(conn, 403, JSON.stringify({ error: 'origin rejected' }));
      return;
    }
    // ②Host 必须是本机环回（防 DNS rebinding：域名解析到 127.0.0.1 后 Host 仍是域名）
    if (req.host !== '' && req.host !== `127.0.0.1:${this.port}` && req.host !== `localhost:${this.port}`) {
      this.sendJson(conn, 403, JSON.stringify({ error: 'host rejected' }));
      return;
    }
    // CORS 预检：不再放行（真实 MCP 客户端不做预检；预检只来自浏览器）
    if (req.method === 'OPTIONS') {
      this.sendHttp(conn, 204, '');
      return;
    }
    // ③tools/call 通道强制 JSON Content-Type（封死 text/plain simple-request 跨域路径）
    if (req.method === 'POST' && (req.path === '/mcp' || req.path === '/' || req.path === '/messages')
      && req.contentType.indexOf('application/json') < 0) {
      this.sendJson(conn, 415, JSON.stringify({ error: 'content-type must be application/json' }));
      return;
    }

    // 健康检查
    if (req.method === 'GET' && (req.path === '/' || req.path === '/health')) {
      this.sendJson(conn, 200, JSON.stringify({ status: 'ok', server: 'DevBox MCP', version: McpServer.version() }));
      return;
    }

    // MCP 主端点（POST /mcp 或 POST /）
    if (req.method === 'POST' && (req.path === '/mcp' || req.path === '/' || req.path === '/messages')) {
      this.handleRpc(conn, req.body);
      return;
    }

    // SSE 端点（GET /sse）— 旧版 MCP Client
    if (req.method === 'GET' && req.path === '/sse') {
      this.handleSse(conn);
      return;
    }

    // 404
    this.sendJson(conn, 404, JSON.stringify({ error: 'Not Found' }));
  }

  /** 处理 JSON-RPC 请求 */
  private handleRpc(conn: Conn, body: string): void {
    let method: string = '';
    let idStr: string = '';
    let toolName: string = '';
    let toolArgs: Record<string, string> = {};

    try {
      const req = JSON.parse(body) as Record<string, Object>;
      method = (req['method'] as string) ?? '';
      const rawId: Object | undefined = req['id'];
      idStr = rawId !== undefined ? JSON.stringify(rawId) : '';
      const params: Record<string, Object> = (req['params'] as Record<string, Object>) ?? {};

      if (method === 'initialize') {
        const info: Record<string, Object> = {};
        info['name'] = 'DevBox';
        info['version'] = McpServer.version();
        const caps: Record<string, Object> = {};
        const toolsCap: Record<string, Object> = {};
        caps['tools'] = toolsCap;
        const result: Record<string, Object> = {};
        result['protocolVersion'] = '2024-11-05';
        result['capabilities'] = caps;
        result['serverInfo'] = info;
        this.sendRpcResult(conn, idStr, result);
        return;
      }

      if (method === 'notifications/initialized') {
        // 无需响应（notification）
        this.sendHttp(conn, 202, '');
        return;
      }

      if (method === 'tools/list') {
        const tools: Record<string, Object>[] = [];
        const defs: McpToolDef[] = McpToolRegistry.tools();
        for (let i = 0; i < defs.length; i++) {
          const t: Record<string, Object> = {};
          t['name'] = defs[i].name;
          t['description'] = defs[i].description;
          // 真实参数 Schema：AI 客户端依赖它生成调用参数
          const props: Record<string, Object> = {};
          const required: string[] = [];
          for (let j = 0; j < defs[i].params.length; j++) {
            const p = defs[i].params[j];
            const prop: Record<string, Object> = {};
            prop['type'] = 'string';
            prop['description'] = p.desc;
            props[p.name] = prop;
            if (p.required) { required.push(p.name); }
          }
          const schema: Record<string, Object> = {};
          schema['type'] = 'object';
          schema['properties'] = props;
          if (required.length > 0) { schema['required'] = required; }
          t['inputSchema'] = schema;
          tools.push(t);
        }
        const result: Record<string, Object> = {};
        result['tools'] = tools;
        this.sendRpcResult(conn, idStr, result);
        return;
      }

      if (method === 'tools/call') {
        toolName = (params['name'] as string) ?? '';
        const rawArgs: Record<string, Object> = (params['arguments'] as Record<string, Object>) ?? {};
        const keys: string[] = Object.keys(rawArgs);
        for (let i = 0; i < keys.length; i++) {
          toolArgs[keys[i]] = `${rawArgs[keys[i]]}`;
        }

        const result: McpToolResult = McpToolRegistry.call(toolName, toolArgs);
        const item: Record<string, Object> = {};
        item['type'] = 'text';
        item['text'] = result.content;
        const contentArr: Record<string, Object>[] = [item];
        const callResult: Record<string, Object> = {};
        callResult['content'] = contentArr;
        callResult['isError'] = result.isError;
        this.sendRpcResult(conn, idStr, callResult);
        return;
      }

      if (method === 'ping') {
        this.sendRpcResult(conn, idStr, {});
        return;
      }

      const errObj: Record<string, Object> = {};
      errObj['code'] = -32601;
      errObj['message'] = `Method not found: ${method}`;
      this.sendRpcError(conn, idStr, errObj);
    } catch (e) {
      const errObj: Record<string, Object> = {};
      errObj['code'] = -32700;
      errObj['message'] = `Parse error: ${e}`;
      this.sendRpcError(conn, idStr, errObj);
    }
  }

  /** SSE 流（保持连接，用于旧版 MCP Client） */
  private handleSse(conn: Conn): void {
    const headers: string[] = [
      'Content-Type: text/event-stream',
      'Cache-Control: no-cache',
      'Connection: keep-alive',
    ];
    // 发送 SSE endpoint 事件
    const sseData: string = `event: endpoint\ndata: /mcp\n\n`;
    this.sendHttp(conn, 200, sseData, headers, false);
    // 保持连接（不关闭，客户端会持续读取）
  }

  /** 发送 JSON-RPC 成功响应 */
  private sendRpcResult(conn: Conn, idStr: string, result: Record<string, Object>): void {
    const resp: Record<string, Object> = {};
    resp['jsonrpc'] = '2.0';
    if (idStr !== '') { resp['id'] = JSON.parse(idStr); }
    resp['result'] = result;
    this.sendJson(conn, 200, JSON.stringify(resp));
  }

  /** 发送 JSON-RPC 错误响应 */
  private sendRpcError(conn: Conn, idStr: string, error: Record<string, Object>): void {
    const resp: Record<string, Object> = {};
    resp['jsonrpc'] = '2.0';
    if (idStr !== '') { resp['id'] = JSON.parse(idStr); }
    resp['error'] = error;
    this.sendJson(conn, 200, JSON.stringify(resp));
  }

  /** 发送 HTTP JSON 响应 */
  private sendJson(conn: Conn, status: number, body: string): void {
    this.sendHttp(conn, status, body, [
      'Content-Type: application/json',
    ]);
  }

  /** 发送 HTTP 响应 */
  private sendHttp(conn: Conn, status: number, body: string, extraHeaders: string[] = [], close: boolean = true): void {
    const statusText: string = status === 200 ? 'OK' : status === 202 ? 'Accepted' : status === 204 ? 'No Content' : status === 404 ? 'Not Found' : 'Error';
    let response: string = `HTTP/1.1 ${status} ${statusText}\r\n`;
    for (let i = 0; i < extraHeaders.length; i++) {
      response += extraHeaders[i] + '\r\n';
    }
    // 响应按 UTF-8 发送，Content-Length 是字节数：按 UTF-16 码元逐个数会把增补平面字符
    // （emoji 等，一个字符占两个码元）算成 6 字节，实际 UTF-8 是 4 字节——客户端按多出的
    // 长度等不齐，只能等到连接关闭才拿到一条被截断的回执。按实际编码结果计数（AdminServer 同款）
    const bodyBytes: Uint8Array = new util.TextEncoder().encodeInto(body);
    response += `Content-Length: ${bodyBytes.length}\r\n`;
    if (close) { response += 'Connection: close\r\n'; }
    response += '\r\n';
    response += body;

    try {
      // 关连接要等这个连接上的响应都发送完成。按固定延时（100 / 500 毫秒）关与发送是并发的：
      // 系统繁忙或响应较大时 close 可能抢先，对端收到半截响应就断开（AdminServer 同款）。
      // 按"在途发送数"计、减到 0 才关，而不是每个响应发完各关各的：同一连接连发的多个请求各有响应，
      // 第一个发完就关会截掉后面的
      McpServer.sending.set(conn, (McpServer.sending.get(conn) ?? 0) + 1);
      conn.send({ data: response }).then(() => {
        McpServer.sentDone(conn, close);
      }).catch(() => {
        McpServer.sentDone(conn, true);   // 发送失败：连接已不可用
      });
    } catch (_) {
      McpServer.sentDone(conn, true);
    }
  }

  /** 一个响应发送结束（成功或失败）：在途数减一；减到 0 时按最后完成的那个响应的指示关连接 */
  private static sentDone(conn: Conn, close: boolean): void {
    const left: number = (McpServer.sending.get(conn) ?? 1) - 1;
    if (left > 0) {
      McpServer.sending.set(conn, left);
      return;
    }
    McpServer.sending.delete(conn);
    if (close) {
      conn.close().catch(() => {});
    }
  }
}
