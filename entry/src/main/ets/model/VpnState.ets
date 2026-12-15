import { fileIo } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

export const BUNDLE_NAME = 'com.tivora.app';
export const ABILITY_NAME = 'VpnExtAbility';
// 内核进程定期改写这个文件，界面进程据此判断 VPN 的实际状态。
const STATUS_FILE = 'vpn-status.json';

/** 内核进程刚启动，尚未开始转发。 */
export const STATE_STARTING = 'starting';
/** 内核正在转发。 */
export const STATE_RUNNING = 'running';
/** 内核启动失败或异常退出。 */
export const STATE_ERROR = 'error';
/** 用户断开后由扩展进程写入。系统若再次拉起扩展进程，读到它就保持空闲，不再建连。 */
export const STATE_STOPPED = 'stopped';
const NODE_FILE = 'vpn-node.txt';

/** 内核进程写入的状态快照。 */
export interface VpnStatus {
  /** starting / running / error */
  state: string;
  /** 进入当前状态的时间（毫秒时间戳） */
  since: number;
  /** 最近一次写入的时间（毫秒时间戳），长时间未更新说明内核进程已不在 */
  at: number;
  /** 出错时的说明 */
  error: string;
}

/** 超过这个时间没有更新，就认为内核进程已经不在。 */
const STALE_AFTER_MS = 6500;

export function writeVpnStatus(dir: string, status: VpnStatus): void {
  const target = `${dir}/${STATUS_FILE}`;
  const temporary = `${target}.tmp`;
  try {
    const file = fileIo.openSync(temporary,
      fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
    try {
      fileIo.writeSync(file.fd, JSON.stringify(status));
    } finally {
      fileIo.closeSync(file);
    }
    // 先写临时文件再改名，界面进程不会读到写了一半的内容。
    fileIo.renameSync(temporary, target);
  } catch (err) {
    hilog.warn(0x0000, 'VpnState', '%{public}s', 'write vpn status failed');
  }
}

/** 读取内核进程的状态；没有记录时返回 null。 */
export function readVpnStatus(dir: string): VpnStatus | null {
  try {
    const status: VpnStatus = JSON.parse(fileIo.readTextSync(`${dir}/${STATUS_FILE}`)) as VpnStatus;
    if (typeof status.at !== 'number' || typeof status.state !== 'string') {
      return null;
    }
    return status;
  } catch (err) {
    return null;
  }
}

/**
 * 记录界面进程选中的节点。连接请求可能由系统重新拉起的扩展进程接管，
 * 那时拿不到启动参数，所以同时写进文件。
 */
export function writeVpnNode(dir: string, node: string): void {
  try {
    const file = fileIo.openSync(`${dir}/${NODE_FILE}`,
      fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
    try {
      fileIo.writeSync(file.fd, node);
    } finally {
      fileIo.closeSync(file);
    }
  } catch (err) {
    hilog.warn(0x0000, 'VpnState', '%{public}s', 'write vpn node failed');
  }
}

/** 读取记录的节点名；没有记录时返回空字符串。 */
export function readVpnNode(dir: string): string {
  try {
    return fileIo.readTextSync(`${dir}/${NODE_FILE}`);
  } catch (err) {
    return '';
  }
}

/** 状态是否仍然有效（内核进程还在定期更新）。 */
export function isFresh(status: VpnStatus | null): boolean {
  return status !== null && Date.now() - status.at < STALE_AFTER_MS;
}
