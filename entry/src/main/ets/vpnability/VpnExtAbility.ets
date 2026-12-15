import { Want } from '@kit.AbilityKit';
import { VpnExtensionAbility, vpnExtension } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { util } from '@kit.ArkTS';
import { fileIo } from '@kit.CoreFileKit';
import clashCore, { CoreStats } from 'libclash_core.so';
import {
  BUNDLE_NAME,
  STATE_ERROR,
  STATE_RUNNING,
  STATE_STARTING,
  STATE_STOPPED,
  VpnStatus,
  readVpnNode,
  readVpnStatus,
  isFresh,
  writeVpnStatus
} from '../model/VpnState';

const DOMAIN = 0x0000;
const TAG = 'VpnExtAbility';
const STATS_INTERVAL_MS = 2000;
// 空闲时检查界面进程是否发起了新的连接请求。
const REQUEST_POLL_MS = 300;

// 虚拟网卡的本地地址。
const TUN_ADDRESS = '198.18.0.1';
// 接管全部流量。
const DEFAULT_ROUTE = '0.0.0.0/0';
// 系统的域名查询发到这个地址后进入虚拟网卡，由内核劫持处理。
const TUN_DNS = '198.18.0.2';
const CONFIG_FILE = 'config.yaml';
// IP 归属地数据库，内核按国家代码分流时使用。
const GEO_DATABASE_FILE = 'Country.mmdb';
// 域名集合数据库，内核按域名集合分流时使用。
const DOMAIN_DATABASE_FILE = 'geosite.dat';

/**
 * VPN 扩展能力：由系统在用户授权后拉起，负责创建虚拟网卡并托管代理内核。
 */
export default class VpnExtAbility extends VpnExtensionAbility {
  private vpnConnection: vpnExtension.VpnConnection | null = null;
  private statsTimer: number = -1;
  // 界面进程选中的节点名。
  private node: string = '';
  // 内核开始转发的时间，用于显示连接时长。
  private runningSince: number = 0;
  private requestTimer: number = -1;
  // 当前是否应当保持连接；onDestroy 之后为 false，尚未开始的启动步骤不再继续。
  private active: boolean = false;

  onCreate(want: Want): void {
    hilog.info(DOMAIN, TAG, '%{public}s', 'VpnExtAbility onCreate');
    const dir = this.context.filesDir;
    const param = (want.parameters?.node as string) ?? '';
    this.node = param !== '' ? param : readVpnNode(dir);
    this.runningSince = 0;
    // 用户断开后，系统可能再次拉起本进程。此时不是新的连接请求，保持空闲，
    // 等界面进程把状态改成“正在启动”后再建连。
    // 只有“正在启动”，或内核进程刚异常退出时留下的新鲜状态，才算连接请求；
    // 进程被直接结束后来不及写“已停止”，过期状态不能当作请求。
    const status = readVpnStatus(dir);
    const requested = status !== null && (status.state === STATE_STARTING || isFresh(status));
    if (!requested) {
      hilog.info(DOMAIN, TAG, '%{public}s', 'not requested, stay idle');
      this.requestTimer = setInterval(() => {
        const latest = readVpnStatus(dir);
        if (latest !== null && latest.state === STATE_STARTING) {
          clearInterval(this.requestTimer);
          this.requestTimer = -1;
          this.node = readVpnNode(dir);
          this.launch();
        }
      }, REQUEST_POLL_MS);
      return;
    }
    this.launch();
  }

  private launch(): void {
    this.active = true;
    writeVpnStatus(this.context.filesDir, this.snapshot(STATE_STARTING));
    this.vpnConnection = vpnExtension.createVpnConnection(this.context);
    this.createTun();
  }

  onDestroy(): void {
    hilog.info(DOMAIN, TAG, '%{public}s', 'VpnExtAbility onDestroy');
    this.active = false;
    if (this.statsTimer !== -1) {
      clearInterval(this.statsTimer);
      this.statsTimer = -1;
    }
    if (this.requestTimer !== -1) {
      clearInterval(this.requestTimer);
      this.requestTimer = -1;
    }
    // 必须最先写入：停内核和销毁 TUN 之后进程随即收尾，那时再写文件会失败。
    const dir = this.context.filesDir;
    writeVpnStatus(dir, this.snapshot(STATE_STOPPED));
    clashCore.stop();
    this.vpnConnection?.destroy().catch((err: BusinessError) => {
      hilog.error(DOMAIN, TAG, 'destroy failed: %{public}s', JSON.stringify(err));
    });
    this.vpnConnection = null;
  }

  private buildRoute(prefix: string): vpnExtension.RouteInfo {
    const parts: string[] = prefix.split('/');
    const address: string = parts[0];
    const route: vpnExtension.RouteInfo = {
      destination: {
        address: { address: address, family: 1 },
        prefixLength: Number(parts[1])
      },
      gateway: { address: '0.0.0.0', family: 1 },
      hasGateway: false,
      isDefaultRoute: true,
      interface: ''
    };
    return route;
  }

  private createTun(): void {
    const config: vpnExtension.VpnConfig = {
      addresses: [
        {
          address: { address: TUN_ADDRESS, family: 1 },
          prefixLength: 32
        }
      ],
      routes: [this.buildRoute(DEFAULT_ROUTE)],
      dnsAddresses: [TUN_DNS],
      mtu: 1400,
      isIPv4Accepted: true,
      // 阻塞模式：没有数据时读取线程等待，而不是立即返回
      isBlocking: true,
      // 应用自身的请求（如下载订阅）不经过自己的 VPN，始终直连：
      // 订阅服务器通常可以直连，经代理节点访问反而可能被对方拒绝。
      blockedApplications: [BUNDLE_NAME]
    };

    this.vpnConnection?.create(config).then((fd: number) => {
      hilog.info(DOMAIN, TAG, 'tun created, fd: %{public}d', fd);
      if (!this.active) {
        hilog.info(DOMAIN, TAG, '%{public}s', 'destroyed before tun ready, skip starting core');
        return;
      }
      this.startCore(fd).catch((err: BusinessError) => {
        this.logError('start core failed', err);
      });
    }).catch((err: BusinessError) => {
      this.logError('create tun failed', err);
    });
  }

  private async startCore(fd: number): Promise<void> {
    // 保护本进程的流量不走 VPN，否则内核连代理服务器的连接会被路由回虚拟网卡。
    await this.vpnConnection?.protectProcessNet();
    const config = await this.readConfig();
    await this.prepareGeoDatabases();
    // 准备期间可能已被断开，这时不再启动内核。
    if (!this.active) {
      hilog.info(DOMAIN, TAG, '%{public}s', 'destroyed while preparing, skip starting core');
      return;
    }
    const started: boolean = clashCore.start(fd, config, this.context.filesDir, this.node);
    hilog.info(DOMAIN, TAG, 'clash core start requested: %{public}s', String(started));
    if (!this.active) {
      clashCore.stop();
      return;
    }
    // 定时把内核状态写给界面进程，界面进程据此显示“正在连接 / 已连接 / 连接失败”。
    this.statsTimer = setInterval(() => {
      const stats: CoreStats = clashCore.getStats();
      hilog.info(DOMAIN, TAG, 'clash core stats: %{public}s', JSON.stringify(stats));
      let state = STATE_STARTING;
      let error = '';
      if (stats.error) {
        state = STATE_ERROR;
        error = stats.error;
      } else if (stats.running) {
        state = STATE_RUNNING;
        if (this.runningSince === 0) {
          this.runningSince = Date.now();
        }
      }
      const since = state === STATE_RUNNING ? this.runningSince : Date.now();
      const status: VpnStatus = { state: state, since: since, at: Date.now(), error: error };
      writeVpnStatus(this.context.filesDir, status);
    }, STATS_INTERVAL_MS);
  }

  private snapshot(state: string): VpnStatus {
    const now = Date.now();
    const status: VpnStatus = { state: state, since: now, at: now, error: '' };
    return status;
  }

  // 内核从工作目录读取这两个文件，读不到时会尝试联网下载；启动前先释放安装包里的那份。
  private async prepareGeoDatabases(): Promise<void> {
    const names: string[] = [GEO_DATABASE_FILE, DOMAIN_DATABASE_FILE];
    for (const name of names) {
      const target = `${this.context.filesDir}/${name}`;
      const data = await this.context.resourceManager.getRawFileContent(name);
      let size = -1;
      try {
        size = fileIo.statSync(target).size;
      } catch (err) {
        hilog.info(DOMAIN, TAG, '%{public}s not present yet', name);
      }
      if (size === data.byteLength) {
        continue;
      }
      const file = fileIo.openSync(target,
        fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      try {
        fileIo.writeSync(file.fd, data.buffer);
      } finally {
        fileIo.closeSync(file);
      }
      hilog.info(DOMAIN, TAG, '%{public}s extracted, %{public}d bytes', name, data.byteLength);
    }
  }

  // 优先读取界面进程合并了导入节点的配置；没有导入过节点时读取安装包里的基础配置。
  private async readConfig(): Promise<string> {
    const merged = `${this.context.filesDir}/${CONFIG_FILE}`;
    try {
      fileIo.accessSync(merged);
      return fileIo.readTextSync(merged);
    } catch (err) {
      // 还没有导入过节点。
    }
    const data = await this.context.resourceManager.getRawFileContent(CONFIG_FILE);
    return util.TextDecoder.create('utf-8').decodeToString(data);
  }

  private logError(message: string, err: Object): void {
    const detail = err instanceof Error ? `${err.name}: ${err.message}\n${err.stack}` : JSON.stringify(err);
    hilog.error(DOMAIN, TAG, '%{public}s: %{public}s', message, detail);
  }
}
