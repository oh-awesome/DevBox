/**
 * TaskQueue —— 分组任务队列（安装排队而非拒绝）
 *
 * 互斥组模型（按共享资源划分，组间真并发）：
 *  - G1 运行时组（install/uninstall/switch）：共写 ~/usr/local 链接/PATH/shell_rc
 *  - G2 pip 组：并发写同 site-packages
 *  - G3 npm 组：并发写同全局 prefix
 * 队列内存态（重启清空）——安装幂等，没执行的任务重新发起即可。
 */

import hilog from '@ohos.hilog';

export interface QueueTask {
  id: string;              // 唯一标识（展示/取消出队）
  label: string;           // 展示名（如 "安装 node 24.19.0"）
  group: string;           // 互斥组（'runtime'/'pip'/'npm'）
  run: () => void;         // 实际执行体（ claim 释放时由队列调度）
  onDrop?: () => void;     // 排队中被移出队列（取消）时通知：run 不会执行，等这个任务结果的调用方据此收尾
}

interface QueueState {
  running: QueueTask | null;
  pending: QueueTask[];
}

export class TaskQueue {

  private static groups: Map<string, QueueState> = new Map<string, QueueState>();

  /** 队列状态快照（顶栏面板渲染源；AppStorage 'task_queue_epoch' 变更通知） */
  static snapshot(): QueueTask[] {
    const out: QueueTask[] = [];
    TaskQueue.groups.forEach((st: QueueState, _k: string) => {
      if (st.running !== null) { out.push(st.running); }
      out.push(...st.pending);
    });
    return out;
  }

  /** 排队数（不含进行中） */
  static pendingCount(): number {
    let n: number = 0;
    TaskQueue.groups.forEach((st: QueueState, _k: string) => { n += st.pending.length; });
    return n;
  }

  /** 总任务数（进行中 + 排队）——badge 用：用户视角"队列中有几个任务" */
  static totalCount(): number {
    let n: number = 0;
    TaskQueue.groups.forEach((st: QueueState, _k: string) => {
      if (st.running !== null) { n += 1; }
      n += st.pending.length;
    });
    return n;
  }

  /** 入队/立即执行（组空闲时直跑）。返回排队位（0=立即执行） */
  static enqueue(task: QueueTask): number {
    const st = TaskQueue.state(task.group);
    // 同 id 去重（防连点重复排队/重复安装）：返回 -1 由调用方拒绝
    if (st.running !== null && st.running.id === task.id) { return -1; }
    for (let i = 0; i < st.pending.length; i++) {
      if (st.pending[i].id === task.id) { return -1; }
    }
    if (st.running === null) {
      st.running = task;
      TaskQueue.notify();
      hilog.info(0x0000, 'testTag', 'TaskQueue.run %{public}s (group=%{public}s)', task.id, task.group);
      task.run();
      return 0;
    }
    st.pending.push(task);
    TaskQueue.notify();
    hilog.info(0x0000, 'testTag', 'TaskQueue.queued %{public}s pos=%{public}d (group=%{public}s)',
      task.id, st.pending.length, task.group);
    return st.pending.length;
  }

  /** 当前任务完成（执行体 onDone 尾部调用：release 并调度队首） */
  static done(group: string): void {
    const st = TaskQueue.state(group);
    st.running = null;
    const next: QueueTask | undefined = st.pending.shift();
    if (next !== undefined) {
      st.running = next;
      TaskQueue.notify();
      hilog.info(0x0000, 'testTag', 'TaskQueue.advance %{public}s (group=%{public}s)', next.id, group);
      next.run();
    } else {
      TaskQueue.notify();
      hilog.info(0x0000, 'testTag', 'TaskQueue.idle (group=%{public}s)', group);
    }
  }

  /** 该 id 的任务是不是某个组此刻正在跑的那个。取消类入口据此分流：排队中的走 dequeue，
   *  running 的走各自的 cancel 通道——两头都不是时哪一边都不该登记 */
  static isRunning(id: string): boolean {
    let running: boolean = false;
    TaskQueue.groups.forEach((st: QueueState, _k: string) => {
      if (st.running !== null && st.running.id === id) { running = true; }
    });
    return running;
  }

  /** 出队（排队中的任务取消；running 不受影响——运行中取消走各自 cancel 通道）。
   *  被移出的任务带 onDrop 时逐个通知。只把它从队列里拿掉的话：run 不会执行，等这个任务结果的
   *  调用方（RuntimeMgr.install / uninstall / setActive 的调用方）永远等不到回调——MCP 派发链停在
   *  "启动中"，工具页的卸载链无人收尾。通知放在遍历之后：被通知的调用方可能入队 / 出队别的任务 */
  static dequeue(id: string): boolean {
    let removed = false;
    const dropped: QueueTask[] = [];
    TaskQueue.groups.forEach((st: QueueState, _k: string) => {
      const before: number = st.pending.length;
      st.pending = st.pending.filter((t: QueueTask): boolean => {
        if (t.id === id) {
          dropped.push(t);
          return false;
        }
        return true;
      });
      if (st.pending.length < before) { removed = true; }
    });
    if (removed) { TaskQueue.notify(); }
    for (let i = 0; i < dropped.length; i++) {
      const notifyDrop = dropped[i].onDrop;
      if (notifyDrop !== undefined) {
        try {
          notifyDrop();
        } catch (e) {
          hilog.error(0x0000, 'testTag', 'TaskQueue.onDrop %{public}s failed: %{public}s', dropped[i].id, `${e}`);
        }
      }
    }
    return removed;
  }

  private static state(group: string): QueueState {
    let st: QueueState | undefined = TaskQueue.groups.get(group);
    if (st === undefined) {
      st = { running: null, pending: [] };
      TaskQueue.groups.set(group, st);
    }
    return st;
  }

  private static notify(): void {
    AppStorage.setOrCreate('task_queue_epoch', Date.now());
  }
}
