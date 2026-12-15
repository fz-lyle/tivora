/**
 * 内核运行状态。
 */
export interface CoreStats {
  /** 内核线程是否在运行 */
  running: boolean;
  /** 内核退出时的错误信息，为空表示正常 */
  error: string;
}

/** 配置中的一个节点。 */
export interface ProxyInfo {
  name: string;
  type: string;
  server: string;
  port: number;
}

/** 节点列表与默认节点。 */
export interface NodeList {
  nodes: ProxyInfo[];
  default: string;
}

/**
 * 解析配置中的节点，供界面列出。
 * @param config Clash 配置文件内容（YAML）
 * @returns `nodes` 为节点列表（不含密码字段），`default` 为分组里的首选节点名
 */
export const listProxies: (config: string) => NodeList;

/**
 * 把导入的节点并入基础配置。
 * 只取各来源的 proxies，通用设置、DNS、分组和规则沿用 base。
 * @param base 应用自带的基础配置（YAML）
 * @param sources 导入的来源配置（YAML），节点按先后顺序排列
 * @returns 合并后的配置文本（YAML）
 * @throws 来源不是有效的 YAML 或其中没有节点时抛出错误
 */
export const mergeConfig: (base: string, sources: string[]) => string;

/**
 * 启动 clash-rs 内核。
 * @param fd VpnConnection.create 返回的 TUN 文件描述符
 * @param config Clash 配置文件内容（YAML）
 * @param cwd 内核的工作目录，用于存放缓存等文件
 * @param node 所选节点名，会放到各手动选择分组的首位；省略时保持配置中的顺序
 * @returns 是否已启动
 */
export const start: (fd: number, config: string, cwd: string, node?: string) => boolean;

/**
 * 请求停止内核。
 */
export const stop: () => void;

/**
 * 获取内核运行状态。
 */
export const getStats: () => CoreStats;
