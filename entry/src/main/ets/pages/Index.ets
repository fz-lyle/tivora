import { Want, common } from '@kit.AbilityKit';
import { vpnExtension, socket } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { preferences } from '@kit.ArkData';
import { curves, display } from '@kit.ArkUI';
import clashCore from 'libclash_core.so';
import { Icon } from '../components/Icon';
import { SheetPanel } from '../components/SheetPanel';
import {
  ProfileSource,
  UPDATE_INTERVALS,
  dueSources,
  errorText,
  importFile,
  importUrl,
  readSources,
  rebuildConfig,
  removeSource
} from '../model/Profiles';
import {
  ABILITY_NAME,
  BUNDLE_NAME,
  STATE_ERROR,
  STATE_RUNNING,
  STATE_STARTING,
  STATE_STOPPED,
  VpnStatus,
  isFresh,
  readVpnStatus,
  writeVpnNode,
  writeVpnStatus
} from '../model/VpnState';

const DOMAIN = 0x0000;
const TAG = 'Index';
const TICK_INTERVAL_MS = 500;
// 应用打开期间，隔这么久检查一次有没有到期的订阅。
const AUTO_CHECK_INTERVAL_MS = 5 * 60 * 1000;
// 自动更新失败后，至少隔这么久才重试。
const AUTO_RETRY_DELAY_MS = 30 * 60 * 1000;
// 等待系统授权弹窗或内核启动的最长时间，超过后回到“未连接”。
const CONNECT_TIMEOUT_MS = 60000;
const LATENCY_TIMEOUT_MS = 3000;
const LATENCY_WORKERS = 6;

const BG = '#0c1928';
const CARD = '#17283b';
const TILE = '#254253';
const ACCENT = '#91f3de';
const MUTED = '#aabacc';
const TEXT = '#f6fbff';
const WARN = '#ffca8b';
const GOLD = '#ffdb80';
// 悬浮导航的配色。
const NAV_UNSELECTED = '#d2e2ed';
const NAV_BORDER = '#2bd7faff';
const HOME_PADDING = 20;
const CARD_HEIGHT = 74;

/** 未连接。 */
const MODE_IDLE = 0;
/** 正在连接。 */
const MODE_CONNECTING = 1;
/** 已连接。 */
const MODE_CONNECTED = 2;
/** 连接失败。 */
const MODE_FAILED = 5;

/** 配置中的一个节点，由原生模块从配置里解析出来。 */
interface ProxyNode {
  name: string;
  type: string;
  server: string;
  port: number;
}

interface NodeList {
  nodes: ProxyNode[];
  /** 分组里的首选节点，作为未选择时的默认节点 */
  default: string;
}

// 节点名中的地区关键字对应的代码，显示在节点左侧的方块里。
const REGIONS: string[][] = [
  ['香港', 'HK'], ['HK', 'HK'], ['HONG', 'HK'],
  ['台湾', 'TW'], ['TAIWAN', 'TW'], ['TW', 'TW'],
  ['日本', 'JP'], ['JP', 'JP'], ['JAPAN', 'JP'],
  ['美国', 'US'], ['USA', 'US'], ['UNITED', 'US'], ['US', 'US'],
  ['新加坡', 'SG'], ['SG', 'SG'], ['SINGAPORE', 'SG'],
  ['韩国', 'KR'], ['韩国', 'KR'], ['KOREA', 'KR'], ['KR', 'KR'],
  ['英国', 'UK'], ['UK', 'UK'], ['UNITED KINGDOM', 'UK'],
  ['德国', 'DE'], ['DE', 'DE'],
  ['法国', 'FR'], ['FR', 'FR'],
  ['加拿大', 'CA'], ['CA', 'CA'],
  ['澳大利亚', 'AU'], ['AU', 'AU'],
  ['印度', 'IN'], ['IN', 'IN'],
  ['俄罗斯', 'RU'], ['RUSSIA', 'RU'], ['RU', 'RU'],
  ['土耳其', 'TR'], ['TR', 'TR'],
  ['泰国', 'TH'], ['TH', 'TH'],
  ['越南', 'VN'], ['VN', 'VN'],
  ['马来西亚', 'MY'], ['MY', 'MY'],
  ['菲律宾', 'PH'], ['PH', 'PH'],
  ['印尼', 'ID'], ['ID', 'ID'],
  ['澳门', 'MO'], ['MACAO', 'MO'], ['MO', 'MO'],
];

function regionOf(name: string): string {
  const upper = name.toUpperCase();
  for (const region of REGIONS) {
    const keyword = region[0];
    // 两个字母的代码按整词匹配，避免 “US” 命中 “RUSSIA” 这类情况。
    const hit = keyword.length <= 2
      ? new RegExp(`(^|[^A-Z])${keyword}($|[^A-Z])`).test(upper)
      : upper.indexOf(keyword) >= 0;
    if (hit) {
      return region[1];
    }
  }
  return '';
}

function describeError(err: Object): string {
  const error = err as Error;
  return `${error.name}: ${error.message}`;
}

function formatDuration(totalSeconds: number): string {
  const seconds = Math.max(0, Math.floor(totalSeconds));
  const hours = Math.floor(seconds / 3600);
  const minutes = Math.floor(seconds / 60) % 60;
  const parts: string[] = [hours, minutes, seconds % 60].map((n: number) => n.toString().padStart(2, '0'));
  return parts.join(':');
}

/** 来源的导入时间，显示为“月/日 时:分”。 */
function sourceTime(at: number): string {
  const date = new Date(at);
  const time: string[] = [date.getHours(), date.getMinutes()].map((n: number) => n.toString().padStart(2, '0'));
  return `${date.getMonth() + 1}/${date.getDate()} ${time.join(':')}`;
}

/** 连接时脉动的光环，只在“正在连接”时出现。 */
@Component
struct PulseRing {
  @State scaleValue: number = 1;

  aboutToAppear(): void {
    animateTo({
      duration: 1000,
      curve: Curve.EaseInOut,
      iterations: -1,
      playMode: PlayMode.Alternate
    }, () => {
      this.scaleValue = 1.12;
    });
  }

  build() {
    Column()
      .width(190)
      .height(190)
      .borderRadius(95)
      .backgroundColor('#2288ffff')
      .scale({ x: this.scaleValue, y: this.scaleValue })
  }
}

@Entry
@Component
struct Index {
  /** 当前页签：0 连接 / 1 节点 / 2 设置 */
  @State tab: number = 0;
  @State mode: number = MODE_IDLE;
  @State errorText: string = '';
  @State clock: string = '00:00:00';
  @State nodes: ProxyNode[] = [];
  @State latency: number[] = [];
  @State selected: string = '';
  @State favorites: string[] = [];
  @State autoReconnect: boolean = true;
  /** 到期的订阅是否自动重新下载 */
  @State autoUpdate: boolean = true;
  /** 订阅自动更新的间隔（小时） */
  @State updateHours: number = 12;
  @State updating: boolean = false;
  /** 最近一次自动更新的失败说明，成功或还没更新过时为空 */
  @State updateNote: string = '';
  /** 上次检查订阅是否到期的时间，避免频繁检查 */
  private lastCheck: number = 0;
  /** 更新失败后，到这个时间点之前不再重试 */
  private retryAt: number = 0;
  @State keyword: string = '';
  @State sources: ProfileSource[] = [];
  /** 导入面板里输入的订阅链接 */
  @State importUrl: string = '';
  @State importBusy: boolean = false;
  @State importError: string = '';
  /** 0 全部 / 1 收藏 */
  @State filter: number = 0;
  /** 当前显示的面板：'' / auth / switch / off / busy / privacy / import / sources */
  @State sheet: string = '';
  @State pendingNode: string = '';
  /** 状态栏区域的高度，由 EntryAbility 写入。 */
  @StorageLink('topInset') topInset: number = 0;
  /** 底部手势区域的高度，由 EntryAbility 写入。 */
  @StorageLink('bottomInset') bottomInset: number = 0;

  private context: common.Context = getContext(this);
  // 屏幕高度（vp），用来计算首页主区域的高度。
  private screenVp: number = 777;
  // 屏幕宽度（vp）。
  private screenWp: number = 388;
  // 小屏（宽 355 或高 640 以内）时导航条和留边更紧凑。
  private compact: boolean = false;
  private settings: RenderingContextSettings = new RenderingContextSettings(true);
  private waveCtx: CanvasRenderingContext2D = new CanvasRenderingContext2D(this.settings);
  private heroWidth: number = 0;
  private heroHeight: number = 0;
  private timer: number = -1;
  // 发起连接的时间，为 0 表示没有进行中的连接。
  private connectAt: number = 0;
  // 内核开始转发的时间。
  private connectSince: number = 0;

  aboutToAppear(): void {
    const info = display.getDefaultDisplaySync();
    const scale = info.densityDPI / 160;
    const widthVp = info.width / scale;
    this.screenVp = info.height / scale;
    this.screenWp = widthVp;
    this.compact = widthVp <= 355 || this.screenVp <= 640;
    this.load().catch((err: BusinessError) => {
      hilog.error(DOMAIN, TAG, 'load failed: %{public}s', describeError(err));
    });
    this.timer = setInterval(() => {
      this.tick();
    }, TICK_INTERVAL_MS);
  }

  aboutToDisappear(): void {
    if (this.timer !== -1) {
      clearInterval(this.timer);
      this.timer = -1;
    }
  }

  onBackPress(): boolean {
    if (this.sheet !== '') {
      this.sheet = '';
      return true;
    }
    if (this.tab !== 0) {
      this.tab = 0;
      return true;
    }
    return false;
  }

  build() {
    Stack({ alignContent: Alignment.Bottom }) {
      // 底色和贴着底边的两团光斑。
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(BG)
      Column()
        .width('100%')
        .height(440)
        .radialGradient({
          center: ['14%', '100%'],
          radius: 300,
          colors: [['#99166064', 0], ['#00166064', 1]]
        })
      Column()
        .width('100%')
        .height(400)
        .radialGradient({
          center: ['89%', '100%'],
          radius: 320,
          colors: [['#99385e99', 0], ['#00385e99', 1]]
        })

      Column() {
        Row({ space: 8 }) {
          Image($rawfile('logo.png'))
            .width(30)
            .height(30)
            .borderRadius(15)
          Text('Tivora')
            .fontSize(20)
            .fontWeight(FontWeight.Bold)
            .fontColor(TEXT)
        }
        .width('100%')
        .padding({ left: 22, right: 22, top: 15 + this.topInset, bottom: 8 })

        if (this.tab === 0) {
          this.homePage()
        } else if (this.tab === 1) {
          this.nodesPage()
        } else {
          this.settingsPage()
        }
      }
      .width('100%')
      .height('100%')

      // 底部渐变，让悬浮导航下方的页面内容过渡到深色。
      Column()
        .width('100%')
        .height(this.reserve())
        .linearGradient({
          angle: 180,
          colors: [['#00071323', 0], ['#38071323', 0.65], ['#70071323', 1]]
        })
        .hitTestBehavior(HitTestMode.None)

      this.dock()

      if (this.sheet !== '') {
        Column()
          .width('100%')
          .height('100%')
          .backgroundColor('#99020c18')
          .backdropBlur(5)
          .transition(TransitionEffect.OPACITY.animation({ duration: 240, curve: Curve.EaseOut }))
          .onClick(() => {
            this.sheet = '';
          })
        this.sheetContent()
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(BG)
  }

  // 导航条左右留出的距离，与页面内容的左右间距一致。
  private dockEdge(): number {
    return this.compact ? 16 : 20;
  }

  private dockHeight(): number {
    return this.compact ? 62 : 72;
  }

  private dockInset(): number {
    return this.compact ? 4 : 6;
  }

  // 导航条距屏幕底部的距离，至少让开底部手势区域。
  private safeBottom(): number {
    return Math.max(12, this.bottomInset);
  }

  // 页面内容底部要预留的高度：导航条 + 上下间距。
  private reserve(): number {
    return this.dockHeight() + this.safeBottom() + 15;
  }

  // 悬浮在底部的导航条，选中的一格带滑块。左右留边放在外层，导航条本身按剩余宽度居中。
  @Builder
  dock() {
    Row() {
      Stack({ alignContent: Alignment.Start }) {
        Column()
          .width('33.333%')
          .height('100%')
          .borderRadius(this.dockHeight() / 2 - this.dockInset())
          .linearGradient({ angle: 165, colors: [['#3b74ebd6', 0], ['#1a4acab5', 1]] })
          .border({ width: 1, color: '#55bfffea' })
          .translate({ x: `${this.tab * 100}%` })
          .hitTestBehavior(HitTestMode.None)
        Row() {
          this.navButton(0, 'power', '连接')
          this.navButton(1, 'globe', '节点')
          this.navButton(2, 'sliders', '设置')
        }
        .width('100%')
        .height('100%')
      }
      .layoutWeight(1)
      .constraintSize({ maxWidth: 440 })
      .height(this.dockHeight())
      .padding(this.dockInset())
      .backgroundColor('#b012293d')
      .linearGradient({ angle: 118, colors: [['#2092c4cf', 0], ['#0092c4cf', 0.53]] })
      .backdropBlur(32)
      .borderRadius(this.dockHeight() / 2)
      .border({ width: 1, color: NAV_BORDER })
      .shadow({ radius: 14, offsetY: 10, color: '#66000000' })
    }
    .width('100%')
    .justifyContent(FlexAlign.Center)
    .padding({ left: this.dockEdge(), right: this.dockEdge(), bottom: this.safeBottom() })
    // 两侧留白不拦截触摸，下面的页面内容照常可以滚动。
    .hitTestBehavior(HitTestMode.Transparent)
  }

  private goTab(index: number): void {
    this.sheet = '';
    animateTo({
      duration: 390,
      curve: curves.cubicBezierCurve(0.25, 0.82, 0.21, 1)
    }, () => {
      this.tab = index;
    })
  }

  @Builder
  navButton(index: number, icon: string, label: string) {
    Column({ space: 4 }) {
      if (this.tab === index) {
        Icon({ kind: icon, color: '#8df5dc', iconSize: 23 })
      } else {
        Icon({ kind: icon, color: NAV_UNSELECTED, iconSize: 23 })
      }
      Text(label)
        .fontSize(12)
        .fontWeight(this.tab === index ? FontWeight.Bold : FontWeight.Medium)
        .fontColor(this.tab === index ? '#8df5dc' : NAV_UNSELECTED)
    }
    .layoutWeight(1)
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .onClick(() => {
      this.goTab(index);
    })
  }

  // ---------------- 连接页 ----------------

  // 首页主区域的高度：让它撑满导航条以上的剩余空间。
  private heroSize(): number {
    const used = 15 + 8 + 30 + this.topInset + CARD_HEIGHT + 8 + 8 + this.reserve();
    return Math.max(320, this.screenVp - used);
  }

  @Builder
  homePage() {
    Scroll() {
      Column() {
        Stack({ alignContent: Alignment.Center }) {
          // 画布宽度是显示区域的两倍，图案只画一次，之后靠平移形成流动效果。
          Canvas(this.waveCtx)
            .width('100%')
            .height('100%')
            .onReady(() => {
              this.drawWaves();
            })
            .onAreaChange((_oldValue: Area, newValue: Area) => {
              this.heroWidth = Number(newValue.width);
              this.heroHeight = Number(newValue.height);
              this.drawWaves();
            })
          Column() {
            Text(this.titleOf())
              .fontSize(26)
              .fontWeight(FontWeight.Bold)
              .fontColor(this.titleColor())
              .margin({ bottom: 6 })
            Text(this.subOf())
              .fontSize(13)
              .fontColor(MUTED)
              .lineHeight(21)
              .maxLines(2)
              .padding({ left: 16, right: 16 })
              .textAlign(TextAlign.Center)
            this.orb()
            if (this.mode === MODE_CONNECTED) {
              Text(`连接时长　${this.clock}`)
                .fontSize(13)
                .fontColor(MUTED)
            }
          }
        }
        .width('100%')
        .height(this.heroSize())
        // 光晕按屏幕宽度取半径，到边缘时已经完全透明，不会出现硬边。
        .radialGradient({
          center: ['50%', '48%'],
          radius: this.screenWp * 0.72,
          colors: [['#20425c', 0], ['#0020425c', 1]]
        })

        Column() {
          Row({ space: 12 }) {
            this.selectedTile()
            Column({ space: 3 }) {
              Text(this.selected !== '' ? this.selected : '尚未选择节点')
                .fontSize(15)
                .fontWeight(FontWeight.Bold)
                .fontColor(TEXT)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
              Text(this.selectedNode()?.type.toUpperCase() ?? `${this.nodes.length} 个节点`)
                .fontSize(13)
                .fontColor(MUTED)
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)
            Icon({ kind: 'arrow', color: MUTED, iconSize: 22 })
          }
          .width('100%')
          .padding(15)
          .backgroundColor(CARD)
          .borderRadius(19)
          .onClick(() => {
            this.goTab(1)
          })
        }
        .width('100%')
        .padding({ left: HOME_PADDING, right: HOME_PADDING, top: 8, bottom: 8 })
      }
      .width('100%')
      .padding({ bottom: this.reserve() })
    }
    .width('100%')
    .layoutWeight(1)
    .align(Alignment.Top)
    .scrollBar(BarState.Off)
  }

  @Builder
  orb() {
    Stack({ alignContent: Alignment.Center }) {
      Column()
        .width(206)
        .height(206)
        .borderRadius(103)
        .backgroundColor('#20aaffff')
        .shadow({ radius: 60, color: '#4560fadd' })
      Column()
        .width(204)
        .height(204)
        .borderRadius(102)
        .backgroundColor('#0984ffed')
      Column()
        .width(174)
        .height(174)
        .borderRadius(87)
        .backgroundColor('#38affff6')
      Column()
        .width(172)
        .height(172)
        .borderRadius(86)
        .backgroundColor('#1598fff7')
      if (this.mode === MODE_CONNECTING) {
        PulseRing()
      }
      Column({ space: 10 }) {
        if (this.mode === MODE_CONNECTED) {
          Icon({ kind: 'power', color: '#a4ffe4', iconSize: 46 })
        } else {
          Icon({ kind: 'power', color: '#0c3442', iconSize: 46 })
        }
        Text(this.actionOf())
          .fontSize(16)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.mode === MODE_CONNECTED ? '#a4ffe4' : '#0c3442')
      }
      .justifyContent(FlexAlign.Center)
      .width(152)
      .height(152)
      .borderRadius(76)
      .onClick(() => {
        this.onAction()
      })
      // 未连接时是浅色渐变，已连接后变为深底亮边。
      .linearGradient(this.mode === MODE_CONNECTED
        ? { angle: 150, colors: [['#123e47', 0], ['#123e47', 1]] }
        : { angle: 150, colors: [['#defff6', 0], ['#7ae5d3', 0.6], ['#58b8c2', 1]] })
      .border(this.mode === MODE_CONNECTED
        ? { width: 2, color: ACCENT }
        : { width: 0, color: '#00000000' })
    }
    .width(206)
    .height(206)
    .margin({ top: 44, bottom: 36 })
  }

  // 直接读取当前选中的节点：带参数的构造器在参数变化时不会刷新。
  @Builder
  selectedTile() {
    Stack({ alignContent: Alignment.Center }) {
      if (regionOf(this.selected)) {
        Text(regionOf(this.selected))
          .fontSize(13)
          .fontWeight(FontWeight.Bold)
          .fontColor(ACCENT)
      } else {
        Icon({ kind: 'bolt', color: ACCENT, iconSize: 22 })
      }
    }
    .width(44)
    .height(44)
    .borderRadius(14)
    .backgroundColor(TILE)
  }

  @Builder
  tile(code: string, size: number) {
    Stack({ alignContent: Alignment.Center }) {
      if (code) {
        Text(code)
          .fontSize(13)
          .fontWeight(FontWeight.Bold)
          .fontColor(ACCENT)
      } else {
        Icon({ kind: 'bolt', color: ACCENT, iconSize: size * 0.5 })
      }
    }
    .width(size)
    .height(size)
    .borderRadius(size * 14 / 44)
    .backgroundColor(TILE)
  }

  // ---------------- 节点页 ----------------

  @Builder
  nodesPage() {
    Scroll() {
      Column() {
        Row({ space: 12 }) {
          Text('选择节点')
            .fontSize(26)
            .fontWeight(FontWeight.Bold)
            .fontColor(TEXT)
            .layoutWeight(1)
          Button('＋ 导入节点')
            .height(44)
            .padding({ left: 14, right: 14 })
            .backgroundColor(ACCENT)
            .fontColor('#123342')
            .fontSize(14)
            .borderRadius(14)
            .onClick(() => {
              this.sheet = 'import'
            })
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
        if (this.nodes.length === 0) {
          // 还没有导入任何节点。
          Column({ space: 8 }) {
            this.tile('', 64)
            Text('暂无节点')
              .fontSize(18)
              .fontWeight(FontWeight.Bold)
              .fontColor(TEXT)
            Text('通过订阅链接或 Clash 配置文件添加节点')
              .fontSize(13)
              .fontColor(MUTED)
          }
          .alignItems(HorizontalAlign.Center)
          .width('100%')
          .margin({ top: 48, bottom: 48 })
        }
        if (this.nodes.length > 0) {
        Text(`管理来源 · ${this.sources.length}　›`)
          .fontSize(15)
          .fontColor(ACCENT)
          .margin({ top: 8 })
          .onClick(() => {
            this.sheet = 'sources'
          })
        Text(this.mode === MODE_CONNECTED ? `已连接 · ${this.selected}，切换时将短暂断网` : '选择后返回首页，点击连接')
          .fontSize(13)
          .fontColor(MUTED)
          .lineHeight(21)
          .margin({ top: 6 })
          .width('100%')
          TextInput({ placeholder: '搜索节点或地区', text: this.keyword })
          .placeholderColor(MUTED)
          .fontColor(TEXT)
          .fontSize(15)
          .backgroundColor(CARD)
          .borderRadius(19)
          .height(48)
          .padding({ left: 14, right: 14 })
          .margin({ top: 12, bottom: 12 })
          .onChange((value: string) => {
            this.keyword = value;
          })
        Row({ space: 22 }) {
          this.filterButton(0, '全部')
          this.filterButton(1, '收藏')
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)

        ForEach(this.visibleNodes(), (node: ProxyNode) => {
          this.nodeRow(node)
        }, (node: ProxyNode) => node.name)
        if (this.visibleNodes().length === 0) {
          Text(this.keyword.trim() === '' ? '暂无收藏，点击节点右侧的星标添加' : '没有匹配节点，请更换关键词')
            .fontSize(13)
            .fontColor(MUTED)
            .margin({ top: 16, bottom: 8 })
        }
        }
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
      .padding({ left: HOME_PADDING, right: HOME_PADDING, top: 16, bottom: this.reserve() })
    }
    .width('100%')
    .layoutWeight(1)
    .align(Alignment.Top)
    .scrollBar(BarState.Off)
  }

  @Builder
  filterButton(index: number, label: string) {
    Text(label)
      .fontSize(13)
      .fontColor(this.filter === index ? ACCENT : MUTED)
      .fontWeight(this.filter === index ? FontWeight.Bold : FontWeight.Normal)
      .padding({ left: 3, right: 3, top: 12, bottom: 12 })
      .onClick(() => {
        this.filter = index;
      })
  }

  @Builder
  nodeRow(node: ProxyNode) {
    Row() {
      Row({ space: 10 }) {
        this.tile(regionOf(node.name), 44)
        Column({ space: 3 }) {
          Row({ space: 4 }) {
            Text(node.name)
              .fontSize(15)
              .fontColor(TEXT)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            if (node.name === this.selected) {
              Text('✓').fontSize(15).fontColor(ACCENT)
            }
          }
          Text(node.type.toUpperCase())
            .fontSize(13)
            .fontColor(MUTED)
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)
        if (this.latencyOf(node.name) > 0) {
          Text(`${this.latencyOf(node.name)} ms`).fontSize(13).fontColor(MUTED)
        }
      }
      .layoutWeight(1)
      .padding({ left: 4, right: 4, top: 10, bottom: 10 })
      .onClick(() => {
        this.pick(node);
      })

      Text(this.isFavorite(node.name) ? '★' : '☆')
        .fontSize(21)
        .fontColor(this.isFavorite(node.name) ? GOLD : '#acc0cc')
        .width(44)
        .textAlign(TextAlign.Center)
        .onClick(() => {
          this.toggleFavorite(node.name);
        })
    }
    .padding({ left: 8, right: 8 })
    .backgroundColor(CARD)
    .borderRadius(19)
    .margin({ top: 8, bottom: 8 })
    .border(node.name === this.selected ? { width: 1, color: '#70ddc9' } : { width: 0, color: '#00000000' })
  }

  // ---------------- 设置页 ----------------

  @Builder
  settingsPage() {
    Scroll() {
      Column() {
        Text('设置')
          .fontSize(26)
          .fontWeight(FontWeight.Bold)
          .fontColor(TEXT)
          .width('100%')
          .margin({ bottom: 20 })
        Text('连接偏好')
          .fontSize(13)
          .fontColor(MUTED)
          .width('100%')
        Row({ space: 12 }) {
          Column({ space: 3 }) {
            Text('断线自动重连')
              .fontSize(15)
              .fontColor(TEXT)
            Text('网络恢复后重试，手动断开后停止')
              .fontSize(13)
              .fontColor(MUTED)
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)
          Toggle({ type: ToggleType.Switch, isOn: this.autoReconnect })
            .width(44)
            .height(26)
            .selectedColor('#239d88')
            .switchPointColor('#ffffff')
            .onChange((isOn: boolean) => {
              this.autoReconnect = isOn;
              this.saveSetting('autoReconnect', isOn);
            })
        }
        .width('100%')
        .padding(15)
        .backgroundColor(CARD)
        .borderRadius(19)
        .margin({ top: 8, bottom: 8 })

        Text('订阅')
          .fontSize(13)
          .fontColor(MUTED)
          .width('100%')
          .margin({ top: 12 })
        Row({ space: 12 }) {
          Column({ space: 3 }) {
            Text('自动更新订阅')
              .fontSize(15)
              .fontColor(TEXT)
            Text('打开应用期间定时检查，更新的节点在下次连接时生效')
              .fontSize(13)
              .fontColor(MUTED)
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)
          Toggle({ type: ToggleType.Switch, isOn: this.autoUpdate })
            .width(44)
            .height(26)
            .selectedColor('#239d88')
            .switchPointColor('#ffffff')
            .onChange((isOn: boolean) => {
              this.autoUpdate = isOn;
              this.saveSetting('autoUpdate', isOn);
            })
        }
        .width('100%')
        .padding(15)
        .backgroundColor(CARD)
        .borderRadius(19)
        .margin({ top: 8 })

        if (this.autoUpdate) {
          Row({ space: 8 }) {
            Text('更新间隔')
              .fontSize(15)
              .fontColor(TEXT)
              .layoutWeight(1)
            ForEach(UPDATE_INTERVALS, (hours: number) => {
              Text(`${hours} 小时`)
                .fontSize(14)
                .fontColor(this.updateHours === hours ? '#123342' : TEXT)
                .padding({ left: 12, right: 12, top: 6, bottom: 6 })
                .backgroundColor(this.updateHours === hours ? ACCENT : TILE)
                .borderRadius(12)
                .onClick(() => {
                  this.updateHours = hours;
                  this.saveSetting('updateHours', hours);
                  this.autoRefresh();
                })
            })
          }
          .width('100%')
          .padding(15)
          .backgroundColor(CARD)
          .borderRadius(19)
          .margin({ top: 8 })
          .alignItems(VerticalAlign.Center)
        }

        Text(this.updateStatus())
          .fontSize(13)
          .fontColor(this.updateNote !== '' ? WARN : MUTED)
          .width('100%')
          .margin({ top: 8 })
          .padding({ left: 4 })

        Text('隐私')
          .fontSize(13)
          .fontColor(MUTED)
          .width('100%')
          .margin({ top: 12 })
        Row() {
          Text('权限与数据说明')
            .fontSize(15)
            .fontColor(TEXT)
            .layoutWeight(1)
          Icon({ kind: 'arrow', color: MUTED, iconSize: 22 })
        }
        .width('100%')
        .padding(15)
        .backgroundColor(CARD)
        .borderRadius(19)
        .margin({ top: 8, bottom: 8 })
        .onClick(() => {
          this.sheet = 'privacy';
        })
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
      .padding({ left: HOME_PADDING, right: HOME_PADDING, top: 16, bottom: this.reserve() })
    }
    .width('100%')
    .layoutWeight(1)
    .align(Alignment.Top)
    .scrollBar(BarState.Off)
  }

  // ---------------- 弹层 ----------------

  @Builder
  sheetContent() {
    if (this.sheet === 'switch') {
      SheetPanel({
        title: `切换到${this.pendingNode}？`,
        description: '切换时会先断开当前节点，期间流量可能经过本地网络。',
        primaryLabel: '确认切换',
        cancelLabel: '取消',
        onPrimary: () => this.switchNode(),
        onCancel: () => this.closeSheet()
      })
    } else if (this.sheet === 'off') {
      SheetPanel({
        title: '断开 VPN？',
        description: '断开后将使用本地网络，自动重连也会停止。',
        primaryLabel: '确认断开',
        cancelLabel: '取消',
        onPrimary: () => this.disconnect(),
        onCancel: () => this.closeSheet()
      })
    } else if (this.sheet === 'busy') {
      SheetPanel({
        title: '正在建立连接',
        description: '请等待连接完成，或取消后再选择节点。',
        primaryLabel: '',
        cancelLabel: '取消连接',
        onCancel: () => this.disconnect()
      })
    } else if (this.sheet === 'privacy') {
      SheetPanel({
        title: '权限与数据说明',
        description: '此应用不会修改系统网络配置。节点配置仅在本机使用，不会上传。收藏和偏好只保存在本机。',
        primaryLabel: '',
        cancelLabel: '关闭',
        onCancel: () => this.closeSheet()
      })
    } else if (this.sheet === 'import') {
      SheetPanel({
        title: '导入节点',
        description: '只读取配置中的节点，分流规则和 DNS 沿用应用内置的设置。导入内容仅保存在本机。',
        primaryLabel: '',
        cancelLabel: '关闭',
        onCancel: () => this.closeSheet(),
        // 用箭头函数包一层，保证构建函数里拿到的 this 是本页面。
        content: () => {
          this.importForm();
        }
      })
    } else if (this.sheet === 'sources') {
      SheetPanel({
        title: '管理来源',
        description: `共 ${this.nodes.length} 个节点`,
        primaryLabel: '',
        cancelLabel: '关闭',
        onCancel: () => this.closeSheet(),
        content: () => {
          this.sourceList();
        }
      })
    }
  }

  // 导入面板：订阅链接或本地文件。
  @Builder
  importForm() {
    Column({ space: 8 }) {
      TextInput({ placeholder: 'https:// 订阅链接', text: this.importUrl })
        .placeholderColor(MUTED)
        .fontColor(TEXT)
        .fontSize(15)
        .backgroundColor(CARD)
        .borderRadius(14)
        .height(48)
        .padding({ left: 14, right: 14 })
        .type(InputType.URL)
        // 键盘弹出时会挡住导入按钮，所以键盘上的“完成”键直接开始导入。
        .enterKeyType(EnterKeyType.Done)
        .onSubmit(() => {
          if (!this.importBusy) {
            this.submitUrl();
          }
        })
        .onChange((value: string) => {
          this.importUrl = value;
        })
      Button(this.importBusy ? '正在导入…' : '从订阅链接导入')
        .width('100%')
        .height(48)
        .enabled(!this.importBusy && this.importUrl.trim() !== '')
        .backgroundColor(ACCENT)
        .fontColor('#123342')
        .fontSize(15)
        .borderRadius(14)
        .onClick(() => {
          this.submitUrl();
        })
      Button('选择本地配置文件')
        .width('100%')
        .height(48)
        .enabled(!this.importBusy)
        .backgroundColor('#243a50')
        .fontColor(TEXT)
        .fontSize(15)
        .borderRadius(14)
        .onClick(() => {
          this.pickFile();
        })
      if (this.importError !== '') {
        Text(this.importError)
          .fontSize(13)
          .fontColor(WARN)
          .width('100%')
      }
    }
    .alignItems(HorizontalAlign.Start)
    .width('100%')
    // 与下方的“关闭”按钮留出间距。
    .margin({ bottom: 8 })
  }

  // 来源列表：每一行显示名称、节点数和导入时间，可单独移除。
  @Builder
  sourceList() {
    Column({ space: 8 }) {
      ForEach(this.sources, (source: ProfileSource) => {
        Row({ space: 10 }) {
          Column({ space: 3 }) {
            Text(source.name)
              .fontSize(15)
              .fontColor(TEXT)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Text(`${source.count} 个节点 · ${sourceTime(source.addedAt)}${source.url === '' ? ' 导入' : ' 更新'}`)
              .fontSize(13)
              .fontColor(MUTED)
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)
          Button('移除')
            .height(36)
            .padding({ left: 14, right: 14 })
            .backgroundColor('#243a50')
            .fontColor(WARN)
            .fontSize(14)
            .borderRadius(12)
            .onClick(() => {
              this.deleteSource(source.id);
            })
        }
        .width('100%')
        .padding(12)
        .backgroundColor(CARD)
        .borderRadius(16)
      }, (source: ProfileSource) => source.id)
    }
    .width('100%')
    .margin({ bottom: 8 })
  }

  // ---------------- 逻辑 ----------------

  private titleOf(): string {
    if (this.mode === MODE_CONNECTED) {
      return '已连接';
    }
    if (this.mode === MODE_CONNECTING) {
      return '正在连接';
    }
    if (this.mode === MODE_FAILED) {
      return '连接失败';
    }
    return '未连接';
  }

  private titleColor(): string {
    if (this.mode === MODE_CONNECTED) {
      return ACCENT;
    }
    return this.mode === MODE_FAILED ? WARN : TEXT;
  }

  private subOf(): string {
    if (this.mode === MODE_CONNECTED) {
      return `当前节点 · ${this.selected}`;
    }
    if (this.mode === MODE_CONNECTING) {
      return '正在建立 VPN 连接';
    }
    if (this.mode === MODE_FAILED) {
      return this.errorText;
    }
    return this.nodes.length === 0 ? '导入节点后即可开始连接' : '当前使用本地网络';
  }

  private actionOf(): string {
    if (this.mode === MODE_CONNECTING) {
      return '取消';
    }
    if (this.mode === MODE_CONNECTED) {
      return '断开连接';
    }
    return this.mode === MODE_FAILED ? '重新连接' : '一键连接';
  }

  private selectedNode(): ProxyNode | null {
    return this.nodes.find((node: ProxyNode) => node.name === this.selected) ?? null;
  }

  private latencyOf(name: string): number {
    const index = this.nodes.findIndex((node: ProxyNode) => node.name === name);
    return index >= 0 ? this.latency[index] : 0;
  }

  private isFavorite(name: string): boolean {
    return this.favorites.indexOf(name) >= 0;
  }

  private toggleFavorite(name: string): void {
    this.favorites = this.isFavorite(name)
      ? this.favorites.filter((item: string) => item !== name)
      : [...this.favorites, name];
    this.saveSetting('favorites', JSON.stringify(this.favorites));
  }

  private visibleNodes(): ProxyNode[] {
    const keyword = this.keyword.trim().toLowerCase();
    return this.nodes.filter((node: ProxyNode) => {
      if (this.filter === 1 && !this.isFavorite(node.name)) {
        return false;
      }
      const haystack = `${node.name} ${node.type} ${regionOf(node.name)}`.toLowerCase();
      return keyword === '' || haystack.indexOf(keyword) >= 0;
    });
  }

  private onAction(): void {
    if (this.mode === MODE_CONNECTING) {
      this.disconnect();
    } else if (this.mode === MODE_CONNECTED) {
      this.sheet = 'off';
    } else if (this.nodes.length === 0) {
      // 还没有可用的节点，先去导入。
      this.openImport();
    } else {
      this.connect();
    }
  }

  private closeSheet(): void {
    this.sheet = '';
  }

  private buildWant(): Want {
    const parameters: Record<string, string> = {};
    parameters['node'] = this.selected;
    const want: Want = {
      deviceId: '',
      bundleName: BUNDLE_NAME,
      abilityName: ABILITY_NAME,
      parameters: parameters
    };
    return want;
  }

  private connect(): void {
    this.sheet = '';
    this.errorText = '';
    this.connectAt = Date.now();
    // 先写入“正在启动”：扩展进程被系统重新拉起时据此判断这是一次新的连接请求。
    const now = Date.now();
    const status: VpnStatus = { state: STATE_STARTING, since: now, at: now, error: '' };
    writeVpnStatus(this.context.filesDir, status);
    writeVpnNode(this.context.filesDir, this.selected);
    vpnExtension.startVpnExtensionAbility(this.buildWant()).catch((err: BusinessError) => {
      hilog.error(DOMAIN, TAG, 'start vpn failed: %{public}s', JSON.stringify(err));
      this.connectAt = 0;
      this.errorText = `启动失败：${err.message}`;
      this.mode = MODE_FAILED;
    });
  }

  private disconnect(): void {
    this.sheet = '';
    this.connectAt = 0;
    const want: Want = { deviceId: '', bundleName: BUNDLE_NAME, abilityName: ABILITY_NAME };
    vpnExtension.stopVpnExtensionAbility(want).catch((err: BusinessError) => {
      hilog.error(DOMAIN, TAG, 'stop vpn failed: %{public}s', JSON.stringify(err));
    });
  }

  // 已连接时换节点：先停止当前连接，等它退出后再用新节点启动。
  private async switchNode(): Promise<void> {
    const node = this.pendingNode;
    this.sheet = '';
    this.selected = node;
    this.saveSetting('node', node);
    const requestAt = Date.now();
    this.disconnect();
    // 等旧实例真正退出后再启动，否则它退出时会把新连接一并关掉。
    const deadline = Date.now() + 5000;
    while (Date.now() < deadline) {
      const status: VpnStatus | null = readVpnStatus(this.context.filesDir);
      if (status !== null && status.state === STATE_STOPPED && status.at >= requestAt) {
        break;
      }
      await new Promise<void>((resolve: () => void) => setTimeout(resolve, 200));
    }
    this.connect();
  }

  private pick(node: ProxyNode): void {
    if (this.mode === MODE_CONNECTING) {
      this.sheet = 'busy';
      return;
    }
    if (node.name === this.selected) {
      this.tab = 0;
      return;
    }
    if (this.mode === MODE_CONNECTED) {
      this.pendingNode = node.name;
      this.sheet = 'switch';
      return;
    }
    this.selected = node.name;
    this.saveSetting('node', node.name);
    this.tab = 0;
  }

  // 定时读取内核进程写入的状态，界面上的连接状态以它为准。
  private tick(): void {
    const status: VpnStatus | null = readVpnStatus(this.context.filesDir);
    let next = MODE_IDLE;
    // 扩展进程退出时写入“已停止”，不必等状态过期就回到未连接。
    if (status !== null && status.state === STATE_STOPPED) {
      next = MODE_IDLE;
    } else if (isFresh(status) && status !== null) {
      if (status.state === STATE_RUNNING) {
        next = MODE_CONNECTED;
        this.connectSince = status.since;
      } else if (status.state === STATE_ERROR) {
        next = MODE_FAILED;
        this.errorText = status.error;
      } else {
        next = MODE_CONNECTING;
      }
    } else if (this.connectAt > 0 && Date.now() - this.connectAt < CONNECT_TIMEOUT_MS) {
      next = MODE_CONNECTING;
    }
    if (next !== this.mode) {
      this.mode = next;
    }
    if (next === MODE_CONNECTED) {
      this.clock = formatDuration((Date.now() - this.connectSince) / 1000);
    }
    if (Date.now() - this.lastCheck > AUTO_CHECK_INTERVAL_MS) {
      this.autoRefresh();
    }
  }

  private async load(checkUpdate: boolean = true): Promise<void> {
    const config = await rebuildConfig(this.context.filesDir, this.context.resourceManager);
    let list: NodeList = { nodes: [], default: '' };
    if (config !== '') {
      list = clashCore.listProxies(config) as NodeList;
    }
    this.nodes = list.nodes;
    this.latency = list.nodes.map((_node: ProxyNode) => 0);
    this.sources = readSources(this.context.filesDir);

    const store = preferences.getPreferencesSync(this.context, { name: 'tide' });
    this.selected = store.getSync('node', '') as string;
    // 之前选中的节点可能已随来源一起被移除，这时回到第一个节点。
    if (this.selectedNode() === null) {
      this.selected = this.nodes[0]?.name ?? '';
    }
    this.favorites = JSON.parse(store.getSync('favorites', '[]') as string) as string[];
    this.autoReconnect = store.getSync('autoReconnect', true) as boolean;
    this.autoUpdate = store.getSync('autoUpdate', true) as boolean;
    this.updateHours = store.getSync('updateHours', 12) as number;
    this.tick();
    if (checkUpdate) {
      this.autoRefresh();
    }
    this.testLatency().catch((err: BusinessError) => {
      hilog.warn(DOMAIN, TAG, 'latency test failed: %{public}s', JSON.stringify(err));
    });
  }

  // 设置页显示的订阅更新状态。
  private updateStatus(): string {
    if (this.updating) {
      return '正在更新订阅…';
    }
    if (this.updateNote !== '') {
      return this.updateNote;
    }
    let latest = 0;
    for (const source of this.sources) {
      if (source.url !== '' && source.addedAt > latest) {
        latest = source.addedAt;
      }
    }
    return latest === 0 ? '还没有导入订阅链接' : `上次更新：${sourceTime(latest)}`;
  }

  // 到期的订阅自动重新下载。单个来源失败时保留原内容，只在设置页说明原因。
  private async autoRefresh(): Promise<void> {
    this.lastCheck = Date.now();
    if (!this.autoUpdate || this.updating || this.importBusy || this.sheet === 'import' || Date.now() < this.retryAt) {
      return;
    }
    const due = dueSources(this.sources, this.updateHours);
    if (due.length === 0) {
      return;
    }
    this.updating = true;
    const failures: string[] = [];
    let refreshError = false;
    try {
      for (const source of due) {
        try {
          await importUrl(this.context.filesDir, source.url);
        } catch (err) {
          failures.push(`${source.name}：${errorText(err)}`);
        }
      }
      try {
        await this.refreshNodes();
      } catch (err) {
        refreshError = true;
      }
    } finally {
      this.updating = false;
    }
    // 有来源失败时保留它的到期时间，稍后重试；全部成功才清掉提示。
    if (failures.length > 0 || refreshError) {
      this.retryAt = Date.now() + AUTO_RETRY_DELAY_MS;
    }
    this.updateNote = failures.length === 0 ? (refreshError ? '更新后的配置没有生效，请重新打开应用' : '') : `更新失败：${failures.join('；')}`;
  }

  private saveSetting(key: string, value: preferences.ValueType): void {
    const store = preferences.getPreferencesSync(this.context, { name: 'tide' });
    store.putSync(key, value);
    store.flushSync();
  }

  // ---------------- 节点导入 ----------------

  private openImport(): void {
    this.importError = '';
    this.sheet = 'import';
  }

  // 重新合并全部来源，并刷新节点列表和当前选中的节点。
  private async refreshNodes(): Promise<void> {
    try {
      await this.load(false);
      if (this.selectedNode() !== null) {
        this.saveSetting('node', this.selected);
      }
    } catch (err) {
      this.importError = errorText(err);
    }
  }

  private async submitUrl(): Promise<void> {
    const url = this.importUrl.trim();
    if (!/^https?:\/\/\S+$/i.test(url)) {
      this.importError = '请输入以 http:// 或 https:// 开头的订阅链接';
      return;
    }
    this.importBusy = true;
    this.importError = '';
    try {
      await importUrl(this.context.filesDir, url);
      this.importUrl = '';
      this.sheet = '';
    } catch (err) {
      this.importError = `导入失败：${errorText(err)}`;
    } finally {
      this.importBusy = false;
    }
    await this.refreshNodes();
  }

  private async pickFile(): Promise<void> {
    this.importBusy = true;
    this.importError = '';
    try {
      if (await importFile(this.context.filesDir, this.context) !== null) {
        this.sheet = '';
      }
    } catch (err) {
      this.importError = `导入失败：${errorText(err)}`;
    } finally {
      this.importBusy = false;
    }
    await this.refreshNodes();
  }

  private async deleteSource(id: string): Promise<void> {
    removeSource(this.context.filesDir, id);
    await this.refreshNodes();
    if (this.sources.length === 0) {
      this.sheet = '';
    }
  }

  // 测量到各个节点服务器的建连耗时，作为挑选节点的参考。
  private async testLatency(): Promise<void> {
    const queue: ProxyNode[] = this.nodes.filter((node: ProxyNode) => node.server !== '' && node.port > 0);
    const worker = async (): Promise<void> => {
      while (queue.length > 0) {
        const node = queue.shift();
        if (node === undefined) {
          return;
        }
        const index = this.nodes.indexOf(node);
        const client = socket.constructTCPSocketInstance();
        const start = Date.now();
        try {
          const address: socket.NetAddress = { address: node.server, port: node.port };
          const options: socket.TCPConnectOptions = { address: address, timeout: LATENCY_TIMEOUT_MS };
          await client.connect(options);
          const elapsed = Date.now() - start;
          if (elapsed < LATENCY_TIMEOUT_MS && index < this.latency.length) {
            this.latency[index] = elapsed;
          }
        } catch (err) {
          // 连不上或超时的节点不显示延迟。
        } finally {
          client.close();
        }
      }
    };
    await Promise.all([worker(), worker(), worker(), worker(), worker(), worker()]);
  }

  // 画出静态的波浪图案：76 条波浪线，越靠下越亮。只在尺寸变化时重画。
  private drawWaves(): void {
    const w = this.heroWidth;
    const h = this.heroHeight;
    if (w <= 0 || h <= 0) {
      return;
    }
    const c = this.waveCtx;
    c.clearRect(0, 0, w, h);
    c.lineWidth = 1;
    for (let i = 0; i <= 75; i++) {
      const t = i / 75;
      c.beginPath();
      for (let x = 0; x <= w; x += 1.5) {
        const u = x / w;
        const y = h * (0.49 + t * 0.28 + 0.10 * Math.sin(u * 6 + t * 4) + 0.043 * Math.sin(11 * u - 3 * t));
        if (x === 0) {
          c.moveTo(x, y);
        } else {
          c.lineTo(x, y);
        }
      }
      c.strokeStyle = `rgba(108, 226, 224, ${0.13 + 0.29 * Math.sin(t * 3)})`;
      c.stroke();
    }
  }
}
