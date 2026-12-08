/**
 * mcp_confirm_page —— MCP 敏感操作确认小窗页面（ConfirmAbility 宿主）
 *
 * 布局遵循应用内弹窗规范（DevDialogPanel 同款）：DevBox 图标 + 左对齐标题条
 * （FS_H3 Medium）+ 分隔线 + 左对齐结构化文案 + 底部按钮靠右（DevBtn 取消
 * plain / 确认 danger）。窗口背景透明 + BG_DIALOG 卡片描边阴影，与应用内
 * 弹窗视觉一致（区别于系统弹窗的图标即应用标识）。
 *
 * 决定经 AdminClient(:18766) 回传 TrayAbility 执行/作废后窗口自毁；
 * ESC = 取消；未决销毁由 ConfirmAbility.onDestroy 兜底 reject。
 */
import { common } from '@kit.AbilityKit';
import { KeyCode } from '@ohos.multimodalInput.keyCode';
import { DevTheme } from '../common/DevTheme';
import { DevBtn, DevToast } from '../common/component';
import { AdminClient, AdminReply } from '../utils/AdminServer';

interface ConfirmReq {
  op: string;
  title: string;
  body: string;
  detail: string;
  ts: number;
}

interface ConfirmSeg {
  text: string;
  bold: boolean;
}

@Entry
@Component
struct McpConfirmPage {
  @StorageProp('themeMode') themeReact: string = 'dark';
  @StorageProp('mcp_confirm') @Watch('onReqChange') reqRaw: string = '';
  @State op: string = '';
  @State body: string = '';
  @State detail: string = '';
  @State done: string = '';
  @State sending: boolean = false;
  @State segs: ConfirmSeg[] = [];
  // 决定回传后"停留一拍再关窗"的定时器：新请求上屏时要撤掉（见 onReqChange）
  private closeTimer: number = -1;

  aboutToAppear(): void {
    this.parse();
  }

  private onReqChange(): void {
    // 上一个操作的决定回传后留一拍才关窗：此时新请求已经上屏，那一记关窗不能再执行——
    // 否则窗口被关，ConfirmAbility.onDestroy 把这条还没人处理过的请求兜底作废
    if (this.closeTimer >= 0) {
      clearTimeout(this.closeTimer);
      this.closeTimer = -1;
    }
    this.done = '';
    this.sending = false;
    this.parse();
  }

  private parse(): void {
    try {
      const req: ConfirmReq = JSON.parse(this.reqRaw) as ConfirmReq;
      if (req.op !== undefined && req.op !== '') {
        this.op = req.op;
        this.body = req.body ?? '';
        this.detail = req.detail ?? '';
        this.buildSegs(this.body);
      }
    } catch (_) {
    }
  }

  /** 「」标记段解析：标记内=组件名（加粗渲染），标记外=普通文本 */
  private buildSegs(body: string): void {
    const segs: ConfirmSeg[] = [];
    let bold: boolean = false;
    let buf: string = '';
    for (let i = 0; i < body.length; i++) {
      const ch: string = body[i];
      if (ch === '「' || ch === '」') {
        if (buf !== '') { segs.push({ text: buf, bold: bold }); }
        buf = '';
        bold = !bold;
      } else {
        buf += ch;
      }
    }
    if (buf !== '') { segs.push({ text: buf, bold: bold }); }
    this.segs = segs;
  }

  private send(kind: 'approve' | 'reject'): void {
    if (this.op === '' || this.sending) { return; }
    this.sending = true;
    // 这次决定针对的操作：回传期间窗口内容可能已被新到的请求替换（singleton 复用窗口）
    const decidedOp: string = this.op;
    // 已决标记（ConfirmAbility.onDestroy 据此判断是否需要兜底 reject）——
    // 注意失败分支要回滚标记，否则"未决销毁兜底"被跳过、请求悬挂 30 分钟
    AppStorage.setOrCreate('mcp_confirm_decided', true);
    AdminClient.postDetail(`confirm.${kind}:${decidedOp}`).then((rep: AdminReply) => {
      let msg: string = kind === 'approve' ? '已确认，操作执行中' : '已取消该操作';
      // 送达情况分三种。托盘是先执行完命令、再回响应（AdminServer.handleClient），
      // 所以"没收到响应"不等于"没执行"：
      //  · delivered：托盘受理了这条命令（响应里 ok 不是 false）
      //  · uncertain：请求可能已经送达，只是没收到完整响应（读超时等）。同意时——操作可能已经执行；
      //    取消时相反——没送达的是取消本身，操作不会被自动执行（下面会补发一次取消）
      //  · 其余：请求没有送达（连不上托盘，或被托盘拒绝——命令处理没有执行），操作未执行
      let delivered: boolean = rep.failure === '';
      const uncertain: boolean = rep.failure === 'read' || rep.failure === 'status';
      let refused: string = '';
      if (delivered) {
        try {
          const r: Record<string, Object> = JSON.parse(rep.text) as Record<string, Object>;
          if (r['ok'] === false) {
            delivered = false;
            refused = r['error'] === undefined ? '' : `${r['error']}`;
          } else if (r['result'] !== undefined && `${r['result']}`.length > 0) {
            msg = `${r['result']}`.slice(0, 80);
          }
        } catch (_) {
        }
      }
      if (!delivered) {
        msg = uncertain ? (kind === 'reject' ? '回传超时，取消可能没有送达，已补发一次取消；这项操作不会自动执行'
          : '回传超时，操作可能已执行，请核对结果')
          : refused.length > 0 ? `回传被拒（${refused}），操作未执行` : '回传失败（托盘进程不可达），操作未执行';
      }
      try {
        DevToast.show(msg);
      } catch (_) {
        // 提示组件出错不能打断后面的收尾：回传失败时要补发作废，否则请求悬挂到过期
      }
      if (!delivered) {
        // 回传失败：不等窗口销毁，直接为这条操作补发作废——之后窗口内容可能被新到的请求替换（单实例复用窗口），
        // 窗口销毁时的兜底就轮不到它。操作其实已经执行过的时候（回传超时），
        // 这次作废在托盘侧只会得到"不存在或已过期"，没有副作用
        AdminClient.postText(`confirm.reject:${decidedOp}`).then((_r: string) => {});
      }
      // 回传期间又来了新的确认请求：屏幕上已是另一条——已决标记与关窗都是它的事，这里一概不动：
      // 它的标记由 bridge 重置过，这里若回滚，窗口销毁时会把用户已经决定的它兜底作废
      if (this.op !== decidedOp) { return; }
      if (!delivered) {
        // 回传失败且这条还在屏上：恢复未决标记，窗口销毁时的兜底会再作废一次
        // （托盘侧对已离开等待队列的操作只回"不存在或已过期"，重复作废无害）
        AppStorage.setOrCreate('mcp_confirm_decided', false);
      }
      // 反馈停留一拍再关窗（失败场景窗口销毁时兜底 reject 会补发作废）。
      // 先撤已有的定时器：同一条操作有两次回传在途时（回传完成前它的通知又被点开），两次都会走到这里，
      // 后一次覆盖句柄之后前一个定时器就撤不掉，到点会把窗口关掉
      if (this.closeTimer >= 0) { clearTimeout(this.closeTimer); }
      this.closeTimer = setTimeout(() => {
        this.closeTimer = -1;
        this.close();
      }, 600);
    });
  }

  private close(): void {
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      // 关窗已发起：此后才到的新请求没人处理过，ConfirmAbility.onDestroy 据此不做兜底作废
      // （它的通知还在，用户再点一次即可）
      AppStorage.setOrCreate('mcp_confirm_closing', true);
      ctx.terminateSelf().catch(() => {
        // 窗口没关掉：除了撤"关窗中"标记，还要撤掉这期间到的请求的免作废标记——窗口还在，
        // 那条请求此刻就在屏上，和别的请求一样等用户处理；用户直接关窗时要照常兜底作废
        AppStorage.setOrCreate('mcp_confirm_closing', false);
        AppStorage.setOrCreate('mcp_confirm_late', '');
      });
    } catch (_) {
      AppStorage.setOrCreate('mcp_confirm_closing', false);
      AppStorage.setOrCreate('mcp_confirm_late', '');
    }
  }

  build() {
    // BG_DIALOG 卡片铺满窗口（描边+阴影同 DevDialogPanel；窗口透明底，圆角外透桌面）
    Column({ space: 0 }) {
      // ── 标题条：应用图标 + 标题（左对齐——DevDialogPanel 同款，区分系统弹窗） ──
      Row({ space: 9 }) {
        Image($r('app.media.DevBoxLogo'))
          .width(18)
          .height(18)
          .borderRadius(4)
        Text($r('app.string.mcp_confirm_page_1'))
          .fontSize(DevTheme.FS_H3)
          .fontWeight(FontWeight.Medium)
          .fontColor(DevTheme.TEXT_PRIMARY)
          .layoutWeight(1)
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 16, bottom: 12 })

      Divider().color(DevTheme.BORDER)

      // ── 结构化文案（左对齐；「」标记段渲染为加粗——组件名突出，无书名号字符） ──
      Column({ space: 8 }) {
        if (this.done !== '') {
          Text(this.done)
            .fontSize(DevTheme.FS_BODY)
            .fontColor(DevTheme.TEXT_SECONDARY)
            .lineHeight(20)
            .width('100%')
        } else {
          Text() {
            ForEach(this.segs, (seg: ConfirmSeg) => {
              Span(seg.text)
                .fontWeight(seg.bold ? FontWeight.Bold : FontWeight.Normal)
                .fontColor(seg.bold ? DevTheme.TEXT_PRIMARY : DevTheme.TEXT_PRIMARY)
            }, (seg: ConfirmSeg) => seg.text)
          }
          .fontSize(DevTheme.FS_BODY)
          .lineHeight(20)
          .width('100%')
        }
        // 副行：预览原文/预检详情（英文 err 弱化展示——信息不丢不抢眼）
        if (this.done === '' && this.detail !== '') {
          Text(this.detail)
            .fontSize(DevTheme.FS_CAPTION)
            .fontColor(DevTheme.TEXT_TERTIARY)
            .lineHeight(16)
            .width('100%')
        }
        if (this.done === '') {
          Text($r('app.string.mcp_confirm_page_2'))
            .fontSize(DevTheme.FS_CAPTION)
            .fontColor(DevTheme.TEXT_TERTIARY)
            .width('100%')
        }
      }
      .width('100%')
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
      .padding({ left: 20, right: 20, top: 12, bottom: 8 })

      // ── 按钮行（靠右——应用内对话框规范；DevBtn 即应用按钮样式） ──
      Row({ space: 10 }) {
        Blank()
        DevBtn({
          text: '取消', buttonSize: 'small', plain: true,
          disabled: this.sending,
          onTap: () => { this.send('reject'); },
        })
        DevBtn({
          text: '确认执行', buttonSize: 'small', danger: true,
          disabled: this.sending,
          onTap: () => { this.send('approve'); },
        })
      }
      .width('100%')
      .padding({ left: 20, right: 20, bottom: 16 })
    }
    .width('100%')
    .height('100%')
    .backgroundColor(DevTheme.BG_DIALOG)
    .borderRadius(DevTheme.RADIUS_LG)
    .border({ width: 1, color: DevTheme.DIALOG_BORDER })
    .clip(true)
    .onKeyEvent((e: KeyEvent) => {
      if (e.type === KeyType.Down && e.keyCode === KeyCode.KEYCODE_ESCAPE) {
        this.send('reject');
      }
    })
  }
}
