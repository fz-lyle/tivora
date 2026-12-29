import { common } from '@kit.AbilityKit';
import { http } from '@kit.NetworkKit';
import { fileIo, picker } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { resourceManager } from '@kit.LocalizationKit';
import clashCore from 'libclash_core.so';

/** 节点数量，由原生模块从配置里统计出来。 */
interface NodeCount {
  nodes: Object[];
}

/** 一个导入来源：订阅链接或本地配置文件。 */
export interface ProfileSource {
  id: string;
  /** 显示名称：订阅链接的主机名或文件名 */
  name: string;
  /** 订阅链接；本地文件为空字符串 */
  url: string;
  /** 导入时的节点数量 */
  count: number;
  /** 最近一次导入或更新的时间（毫秒时间戳） */
  addedAt: number;
}

// 订阅自动更新的间隔可选值（小时）。
export const UPDATE_INTERVALS: number[] = [6, 12, 24];

/** 按更新间隔筛选出到期的订阅来源；本地文件不参与自动更新。 */
export function dueSources(sources: ProfileSource[], intervalHours: number): ProfileSource[] {
  const deadline = Date.now() - intervalHours * 60 * 60 * 1000;
  return sources.filter((source: ProfileSource) => source.url !== '' && source.addedAt < deadline);
}

// 应用自带的基础配置：通用设置、分组和规则，不含节点。
const BASE_FILE = 'config.yaml';
// 导入的来源配置保存在这个子目录下，文件名是来源 id。
const SOURCE_DIR = 'profiles';
// 来源列表。
const SOURCE_LIST = 'profiles.json';
// 合并后交给内核的配置。
const MERGED_FILE = 'config.yaml';
// 订阅服务器只对 Clash 客户端返回 YAML 配置。
const USER_AGENT = 'clash-verge/v2.0.0';
// 单个来源配置的大小上限。
const MAX_BYTES = 5 * 1024 * 1024;

export function readSources(dir: string): ProfileSource[] {
  try {
    const sources: ProfileSource[] = JSON.parse(fileIo.readTextSync(`${dir}/${SOURCE_LIST}`)) as ProfileSource[];
    return Array.isArray(sources) ? sources : [];
  } catch (err) {
    return [];
  }
}

export function sourceDir(dir: string): string {
  return `${dir}/${SOURCE_DIR}`;
}

/** 读取全部来源并与基础配置合并，写出内核用的配置。返回合并后的文本；没有来源时返回空字符串。 */
export async function rebuildConfig(dir: string, resources: resourceManager.ResourceManager): Promise<string> {
  const sources = readSources(dir);
  const target = `${dir}/${MERGED_FILE}`;
  if (sources.length === 0) {
    try {
      fileIo.unlinkSync(target);
    } catch (err) {
      // 还没有生成过合并配置。
    }
    return '';
  }
  const base = util.TextDecoder.create('utf-8').decodeToString(await resources.getRawFileContent(BASE_FILE));
  const contents: string[] = sources.map((source: ProfileSource) => readText(`${dir}/${SOURCE_DIR}/${source.id}.yaml`));
  const config: string = clashCore.mergeConfig(base, contents);
  writeText(target, config);
  return config;
}

/** 下载订阅并保存为一个来源。同一链接再次导入时替换原来的内容。 */
export async function importUrl(dir: string, url: string): Promise<ProfileSource> {
  const client = http.createHttp();
  let content = '';
  try {
    const header: Record<string, string> = { 'User-Agent': USER_AGENT };
    const options: http.HttpRequestOptions = {
      method: http.RequestMethod.GET,
      expectDataType: http.HttpDataType.STRING,
      header: header,
      connectTimeout: 15000,
      readTimeout: 30000
    };
    const response = await client.request(url, options);
    if (response.responseCode !== 200) {
      throw new Error(`订阅服务器返回 ${response.responseCode}`);
    }
    content = response.result as string;
  } finally {
    client.destroy();
  }
  return saveSource(dir, content, hostOf(url), url);
}

/** 通过系统文件选择器选一份本地配置并保存为一个来源。用户取消选择时返回 null。 */
export async function importFile(dir: string, context: common.Context): Promise<ProfileSource | null> {
  const options = new picker.DocumentSelectOptions();
  options.maxSelectNumber = 1;
  options.fileSuffixFilters = ['.yaml', '.yml'];
  const uris: Array<string> = await new picker.DocumentViewPicker(context).select(options);
  if (uris.length === 0) {
    return null;
  }
  const uri = uris[0];
  // 选择器返回的是 file:// 开头的地址，不能当普通路径用，要先打开再按描述符读取。
  const file: fileIo.File = await fileIo.open(uri, fileIo.OpenMode.READ_ONLY);
  let content: string;
  try {
    const buffer = new ArrayBuffer(MAX_BYTES + 1);
    const size: number = await fileIo.read(file.fd, buffer);
    if (size > MAX_BYTES) {
      throw new Error('文件超过 5 MB，无法导入');
    }
    content = util.TextDecoder.create('utf-8').decodeToString(new Uint8Array(buffer.slice(0, size)));
  } finally {
    await fileIo.close(file);
  }
  return saveSource(dir, content, nameOf(uri), '');
}

export function removeSource(dir: string, id: string): void {
  const kept = readSources(dir).filter((source: ProfileSource) => source.id !== id);
  writeText(`${dir}/${SOURCE_LIST}`, JSON.stringify(kept));
  try {
    fileIo.unlinkSync(`${dir}/${SOURCE_DIR}/${id}.yaml`);
  } catch (err) {
    // 来源文件已经不存在。
  }
}

export function errorText(err: Object): string {
  if (err instanceof Error) {
    return err.message;
  }
  // 网络请求抛出的是带错误码的对象，直接转成文字会是一大串原始信息，这里换成能看懂的说明。
  const error = err as Record<string, Object>;
  const code = error.code;
  if (code === 2300028) {
    return '连接订阅服务器超时，请检查手机网络，或切换到 Wi-Fi 后重试';
  }
  if (code === 2300006 || code === 2300007) {
    return '无法连接订阅服务器，请检查手机网络后重试';
  }
  const message = error.message;
  return typeof message === 'string' && message !== '' ? message : '未知错误';
}

// 保存来源内容并更新来源列表；内容里没有节点时抛出错误。
function saveSource(dir: string, content: string, name: string, url: string): ProfileSource {
  const list: NodeCount = clashCore.listProxies(content) as NodeCount;
  const count = list.nodes.length;
  if (count === 0) {
    throw new Error('内容里没有节点');
  }
  const sources = readSources(dir);
  // 同一链接只保留一份，再次导入或自动更新时替换原来的内容，并保留它在列表里的位置。
  const index = url === '' ? -1 : sources.findIndex((source: ProfileSource) => source.url === url);
  const addedAt = Date.now();
  const source: ProfileSource = { id: addedAt.toString(), name: name, url: url, count: count, addedAt: addedAt };
  const folder = `${dir}/${SOURCE_DIR}`;
  try {
    fileIo.mkdirSync(folder);
  } catch (err) {
    // 目录已存在。
  }
  writeText(`${folder}/${source.id}.yaml`, content);
  if (index < 0) {
    sources.push(source);
  } else {
    const old = sources[index];
    sources[index] = source;
    try {
      fileIo.unlinkSync(`${folder}/${old.id}.yaml`);
    } catch (err) {
      // 原来的文件已经不存在。
    }
  }
  writeText(`${dir}/${SOURCE_LIST}`, JSON.stringify(sources));
  return source;
}

function writeText(path: string, text: string): void {
  const file = fileIo.openSync(path, fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
  try {
    fileIo.writeSync(file.fd, text);
  } finally {
    fileIo.closeSync(file);
  }
}

function readText(path: string): string {
  return fileIo.readTextSync(path);
}

function hostOf(url: string): string {
  const match = /^[a-zA-Z][a-zA-Z0-9+.-]*:\/\/([^\/:?#]+)/.exec(url);
  return match !== null ? match[1] : url;
}

function nameOf(uri: string): string {
  const parts = uri.split('/');
  const last = parts[parts.length - 1];
  let name = last;
  try {
    name = decodeURIComponent(last);
  } catch (err) {
    // 文件名不是编码过的。
  }
  return name === '' ? '本地配置' : name;
}
