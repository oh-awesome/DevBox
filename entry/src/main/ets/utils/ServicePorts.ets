/**
 * 本机服务的端口。MCP 服务（HTTP，JSON-RPC）和管理通道（确认回传、开关 MCP）各一个常量。
 * 监听的一方、访问的一方、界面上展示给用户的接入配置、来源校验（Host 头）都从这里取——
 * 端口号分别写在几个文件里的话，改一处容易漏掉别的
 */
export class ServicePorts {
  /** MCP 服务（只监听 127.0.0.1） */
  static readonly MCP: number = 18765;
  /** 管理通道（只监听 127.0.0.1） */
  static readonly ADMIN: number = 18766;
}
