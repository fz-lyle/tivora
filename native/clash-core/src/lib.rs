//! 鸿蒙原生模块：接收 VpnExtensionAbility 创建的 TUN 描述符，交给 clash-rs 内核转发。
//!
//! 通过 Node-API 暴露给 ArkTS：
//! - `listProxies(config)`：解析配置中的节点，返回 `{ nodes, default }`
//! - `mergeConfig(base, sources)`：把导入的节点并入基础配置，返回合并后的配置文本
//! - `start(fd, config, cwd, node)`：注入 TUN 配置并把所选节点放到分组首位后启动内核，返回是否已启动
//! - `stop()`：请求停止内核
//! - `getStats()`：返回 `{ running, error }`

// 手写的 Node-API 封装沿用 2021 版的约定：unsafe 函数体内不再逐行包裹 unsafe 块。
#![allow(unsafe_op_in_unsafe_fn)]

use std::{
    ffi::{c_char, c_int, c_uint, c_void, CStr, CString},
    io::{self, Write},
    sync::Mutex,
};

use clash_lib::{Config, Options, TokioRuntime, shutdown, start_scaffold};
use tracing_subscriber::fmt::MakeWriter;

type NapiEnv = *mut c_void;
type NapiValue = *mut c_void;
type NapiCallbackInfo = *mut c_void;
type NapiCallback = Option<unsafe extern "C" fn(NapiEnv, NapiCallbackInfo) -> NapiValue>;
type NapiAddonRegisterFunc = Option<unsafe extern "C" fn(NapiEnv, NapiValue) -> NapiValue>;

/// 与 SDK 中 node_api.h 的 napi_module 布局一致。
#[repr(C)]
struct NapiModule {
    nm_version: c_int,
    nm_flags: c_uint,
    nm_filename: *const c_char,
    nm_register_func: NapiAddonRegisterFunc,
    nm_modname: *const c_char,
    nm_priv: *mut c_void,
    reserved: [*mut c_void; 4],
}

#[link(name = "ace_napi.z")]
unsafe extern "C" {
    fn napi_module_register(module: *mut NapiModule);
    fn napi_create_object(env: NapiEnv, result: *mut NapiValue) -> c_int;
    fn napi_create_function(
        env: NapiEnv,
        utf8name: *const c_char,
        length: usize,
        cb: NapiCallback,
        data: *mut c_void,
        result: *mut NapiValue,
    ) -> c_int;
    fn napi_set_named_property(env: NapiEnv, object: NapiValue, utf8name: *const c_char, value: NapiValue) -> c_int;
    fn napi_get_cb_info(
        env: NapiEnv,
        info: NapiCallbackInfo,
        argc: *mut usize,
        argv: *mut NapiValue,
        this_arg: *mut NapiValue,
        data: *mut *mut c_void,
    ) -> c_int;
    fn napi_get_value_int32(env: NapiEnv, value: NapiValue, result: *mut c_int) -> c_int;
    fn napi_get_value_string_utf8(
        env: NapiEnv,
        value: NapiValue,
        buf: *mut c_char,
        buf_size: usize,
        result: *mut usize,
    ) -> c_int;
    fn napi_create_string_utf8(env: NapiEnv, str: *const c_char, length: usize, result: *mut NapiValue) -> c_int;
    fn napi_get_boolean(env: NapiEnv, value: bool, result: *mut NapiValue) -> c_int;
    fn napi_create_int32(env: NapiEnv, value: c_int, result: *mut NapiValue) -> c_int;
    fn napi_create_array_with_length(env: NapiEnv, length: usize, result: *mut NapiValue) -> c_int;
    fn napi_set_element(env: NapiEnv, object: NapiValue, index: u32, value: NapiValue) -> c_int;
    fn napi_get_array_length(env: NapiEnv, value: NapiValue, result: *mut u32) -> c_int;
    fn napi_get_element(env: NapiEnv, object: NapiValue, index: u32, result: *mut NapiValue) -> c_int;
    fn napi_throw_error(env: NapiEnv, code: *const c_char, msg: *const c_char) -> c_int;
}

#[link(name = "hilog_ndk.z")]
unsafe extern "C" {
    fn OH_LOG_Print(log_type: c_int, level: c_int, domain: c_uint, tag: *const c_char, fmt: *const c_char, ...) -> c_int;
}

const LOG_APP: c_int = 0;
const LOG_DEBUG: c_int = 3;
const LOG_INFO: c_int = 4;
const LOG_WARN: c_int = 5;
const LOG_ERROR: c_int = 6;
const LOG_DOMAIN: c_uint = 0xFF00;
/// 与 ArkTS 侧 VpnConfig 的 mtu 保持一致。
const TUN_MTU: u16 = 1400;

/// 输出一行到系统日志（hilog），可在 `hdc shell hilog | grep ClashCore` 中查看。
fn hilog(level: c_int, line: &str) {
    let line = CString::new(line.trim_end()).unwrap_or_default();
    if line.as_bytes().is_empty() {
        return;
    }
    unsafe {
        OH_LOG_Print(LOG_APP, level, LOG_DOMAIN, c"ClashCore".as_ptr(), c"%{public}s".as_ptr(), line.as_ptr());
    }
}

/// tracing 的输出目标：按行写入 hilog。
struct HilogWriter;

impl MakeWriter<'_> for HilogWriter {
    type Writer = HilogGuard;

    fn make_writer(&self) -> Self::Writer {
        HilogGuard { buf: String::new() }
    }
}

struct HilogGuard {
    buf: String,
}

impl Write for HilogGuard {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        self.buf.push_str(&String::from_utf8_lossy(buf));
        while let Some(pos) = self.buf.find('\n') {
            let line: String = self.buf.drain(..=pos).collect();
            // 日志行以级别开头（如 " INFO ..."），据此选择 hilog 级别。
            let level = match line.trim_start().get(..5) {
                Some("TRACE") | Some("DEBUG") => LOG_DEBUG,
                Some("INFO ") => LOG_INFO,
                Some("WARN ") => LOG_WARN,
                Some("ERROR") => LOG_ERROR,
                _ => LOG_INFO,
            };
            hilog(level, &line);
        }
        Ok(buf.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

/// 安装日志订阅。需在内核启动前调用；内核自带的日志初始化会因已有全局订阅而跳过。
fn init_logging(level: &str) {
    let _ = tracing_subscriber::fmt()
        .with_env_filter(level)
        .with_ansi(false)
        .with_target(false)
        .with_file(false)
        .with_line_number(false)
        .compact()
        .with_writer(HilogWriter)
        .try_init();
    // 把其他 crate 通过 log 进行的输出也转到 tracing。
    let _ = tracing_log::LogTracer::init();
}

struct CoreState {
    running: bool,
    error: String,
}

static STATE: Mutex<CoreState> = Mutex::new(CoreState {
    running: false,
    error: String::new(),
});

/// 把平台相关的 TUN 设置写入配置，并返回完整配置文本和日志级别。
/// 路由由 VpnConfig 管理，这里不让内核改动系统路由。
/// `node` 为用户选中的节点名：放进每个包含它的手动选择分组的首位，内核默认使用分组里的第一个节点。
fn build_config(template: &str, fd: c_int, mtu: u16, node: Option<&str>) -> Result<(String, String), String> {
    use serde_yaml::{Mapping, Value};

    let mut root: Mapping =
        serde_yaml::from_str(template).map_err(|e| format!("配置解析失败: {e}"))?;
    let mut tun = root
        .get(Value::String("tun".into()))
        .and_then(Value::as_mapping)
        .cloned()
        .unwrap_or_default();
    for key in ["routes", "route-all", "route-address", "route-exclude-address", "auto-redirect", "so-mark"] {
        tun.remove(key);
    }
    for (key, value) in [
        ("enable", Value::Bool(true)),
        ("device-id", Value::String(format!("fd://{fd}"))),
        ("auto-route", Value::Bool(false)),
        ("auto-detect-interface", Value::Bool(false)),
        ("mtu", Value::Number(mtu.into())),
    ] {
        tun.insert(key.into(), value);
    }
    root.insert("tun".into(), Value::Mapping(tun));

    if let Some(node) = node {
        if let Some(Value::Sequence(groups)) = root.get_mut(Value::String("proxy-groups".into())) {
            for group in groups.iter_mut().filter_map(Value::as_mapping_mut) {
                let is_select = matches!(group.get(Value::String("type".into())), Some(Value::String(t)) if t == "select");
                let Some(Value::Sequence(members)) = (is_select.then_some(group)).and_then(|g| g.get_mut(Value::String("proxies".into())))
                else {
                    continue;
                };
                let is_selected = |member: &Value| {
                    matches!(member, Value::String(name) if name == node)
                };
                let contained = members.iter().any(is_selected);
                members.retain(|member| !is_selected(member));
                if contained {
                    members.insert(0, Value::String(node.to_string()));
                }
            }
        }
    }

    let level = match root.get(Value::String("log-level".into())) {
        Some(Value::String(level)) => level.clone(),
        _ => "info".to_string(),
    };
    serde_yaml::to_string(&root).map(|text| (text, level)).map_err(|e| format!("配置序列化失败: {e}"))
}

/// 读取字符串参数。
unsafe fn read_string(env: NapiEnv, value: NapiValue) -> Option<String> {
    let mut len = 0usize;
    if napi_get_value_string_utf8(env, value, std::ptr::null_mut(), 0, &mut len) != 0 {
        return None;
    }
    let mut buf = vec![0u8; len + 1];
    if napi_get_value_string_utf8(env, value, buf.as_mut_ptr() as *mut c_char, buf.len(), &mut len) != 0 {
        return None;
    }
    Some(String::from_utf8_lossy(&buf[..len]).into_owned())
}

/// 读取 `start` 的参数：(fd, config, cwd, node)，`node` 可省略。
unsafe fn read_start_args(env: NapiEnv, info: NapiCallbackInfo) -> Option<(c_int, String, String, Option<String>)> {
    let mut argc = 4usize;
    let mut argv = [std::ptr::null_mut::<c_void>(); 4];
    napi_get_cb_info(env, info, &mut argc, argv.as_mut_ptr(), std::ptr::null_mut(), std::ptr::null_mut());
    if argc < 3 {
        return None;
    }
    let mut fd = 0;
    if napi_get_value_int32(env, argv[0], &mut fd) != 0 || fd <= 0 {
        return None;
    }
    let config = read_string(env, argv[1])?;
    let cwd = read_string(env, argv[2])?;
    let node = if argc >= 4 { read_string(env, argv[3]) } else { None };
    Some((fd, config, cwd, node))
}

/// 把导入的节点并入基础配置，返回合并后的配置文本。
///
/// 只取各来源的 `proxies`；通用设置、DNS、分组和规则都沿用基础配置。
/// 导入的节点会加进各个手动选择分组（只含 DIRECT / REJECT 的分组除外，例如直连），
/// 节点会排在分组原有成员之后。重名的节点在名称后加 “(2)”、“(3)” 区分。
fn merge_config(base: &str, sources: &[String]) -> Result<String, String> {
    use serde_yaml::{Mapping, Value};

    let mut root: Mapping = serde_yaml::from_str(base).map_err(|_| "基础配置解析失败".to_string())?;
    let group_names: Vec<String> = root
        .get(Value::String("proxy-groups".into()))
        .and_then(Value::as_sequence)
        .map(|groups| {
            groups
                .iter()
                .filter_map(|group| group.get("name").and_then(Value::as_str))
                .map(str::to_string)
                .collect()
        })
        .unwrap_or_default();

    let mut names: Vec<String> = Vec::new();
    let mut proxies: Vec<Value> = Vec::new();
    for source in sources {
        let value: Value = serde_yaml::from_str(source).map_err(|_| "内容不是有效的 YAML 配置".to_string())?;
        let list = value
            .get("proxies")
            .and_then(Value::as_sequence)
            .ok_or_else(|| "内容里没有节点列表（proxies）".to_string())?;
        for item in list {
            let Some(proxy) = item.as_mapping() else { continue };
            let Some(name) = proxy.get("name").and_then(Value::as_str) else { continue };
            let mut unique = name.to_string();
            let mut ordinal = 2;
            while names.contains(&unique) {
                unique = format!("{name} ({ordinal})");
                ordinal += 1;
            }
            let mut proxy = proxy.clone();
            proxy.insert(Value::String("name".into()), Value::String(unique.clone()));
            names.push(unique);
            proxies.push(Value::Mapping(proxy));
        }
    }
    if proxies.is_empty() {
        return Err("内容里没有节点".to_string());
    }
    root.insert(Value::String("proxies".into()), Value::Sequence(proxies));

    let imported: Vec<Value> = names.iter().map(|name| Value::String(name.clone())).collect();
    if let Some(Value::Sequence(groups)) = root.get_mut(Value::String("proxy-groups".into())) {
        for group in groups.iter_mut().filter_map(Value::as_mapping_mut) {
            let is_select = matches!(group.get(Value::String("type".into())), Some(Value::String(t)) if t == "select");
            let Some(Value::Sequence(members)) = (is_select.then_some(group)).and_then(|g| g.get_mut(Value::String("proxies".into())))
            else {
                continue;
            };
            let is_builtin = |member: &Value| {
                match member.as_str() {
                    Some("DIRECT" | "REJECT") => true,
                    Some(name) => group_names.iter().any(|group| group == name),
                    None => false,
                }
            };
            let direct_only = !members.is_empty() && members.iter().all(is_builtin);
            if !direct_only {
                members.extend(imported.iter().cloned());
            }
        }
    }

    serde_yaml::to_string(&root).map_err(|e| format!("配置序列化失败: {e}"))
}

/// 读取 `listProxies` 等函数的唯一字符串参数。
unsafe fn read_string_arg(env: NapiEnv, info: NapiCallbackInfo) -> Option<String> {
    let mut argc = 1usize;
    let mut argv = [std::ptr::null_mut::<c_void>(); 1];
    napi_get_cb_info(env, info, &mut argc, argv.as_mut_ptr(), std::ptr::null_mut(), std::ptr::null_mut());
    if argc < 1 {
        return None;
    }
    read_string(env, argv[0])
}

unsafe fn throw(env: NapiEnv, msg: &str) -> NapiValue {
    let msg = CString::new(msg).unwrap_or_default();
    napi_throw_error(env, std::ptr::null(), msg.as_ptr());
    std::ptr::null_mut()
}

unsafe extern "C" fn start(env: NapiEnv, info: NapiCallbackInfo) -> NapiValue {
    let Some((fd, template, cwd, node)) = read_start_args(env, info) else {
        return throw(env, "start(fd: number, config: string, cwd: string, node?: string) requires valid arguments");
    };
    let (config, level) = match build_config(&template, fd, TUN_MTU, node.as_deref()) {
        Ok(result) => result,
        Err(e) => return throw(env, &e),
    };

    // 切换节点时会在同一个进程里停止后立刻重启，先等上一个内核线程退出。
    if let Ok(root) = serde_yaml::from_str::<serde_yaml::Value>(&config) {
        let head = root
            .get("proxy-groups")
            .and_then(|groups| groups.as_sequence())
            .and_then(|groups| groups.first())
            .and_then(|group| group.get("proxies"))
            .and_then(|members| members.as_sequence())
            .and_then(|members| members.first())
            .and_then(|member| member.as_str())
            .unwrap_or_default();
        hilog(LOG_INFO, &format!("first node of the first group: {head}"));
    }
    if STATE.lock().unwrap().running {
        shutdown();
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
        while STATE.lock().unwrap().running {
            if std::time::Instant::now() > deadline {
                return throw(env, "clash core is still stopping");
            }
            std::thread::sleep(std::time::Duration::from_millis(100));
        }
    }
    {
        let mut state = STATE.lock().unwrap();
        state.running = true;
        state.error.clear();
    }

    let spawned = std::thread::Builder::new()
        .name("clash-core".into())
        .spawn(move || {
            init_logging(&level);
            hilog(LOG_INFO, &format!("clash core starting with tun fd {fd}"));
            let options = Options {
                config: Config::Str(config),
                cwd: Some(cwd),
                rt: Some(TokioRuntime::MultiThread),
                log_file: None,
                config_path: None,
            };
            let result = start_scaffold(options);
            let mut state = STATE.lock().unwrap();
            state.running = false;
            if let Err(e) = result {
                state.error = e.to_string();
                hilog(LOG_ERROR, &format!("clash core stopped with error: {e}"));
            } else {
                hilog(LOG_INFO, "clash core stopped");
            }
        });
    if spawned.is_err() {
        let mut state = STATE.lock().unwrap();
        state.running = false;
        state.error = "failed to spawn clash core thread".into();
        return throw(env, "failed to spawn clash core thread");
    }

    let mut result = std::ptr::null_mut();
    napi_get_boolean(env, true, &mut result);
    result
}

/// 解析配置中的节点，供界面列出。只返回名称、协议和服务器地址，不包含密码等字段。
///
/// 直接返回数组而不是 JSON 文本：界面的 JSON 解析对这个字符串会间歇性报错。
unsafe extern "C" fn list_proxies(env: NapiEnv, info: NapiCallbackInfo) -> NapiValue {
    let Some(template) = read_string_arg(env, info) else {
        return throw(env, "listProxies(config: string) requires a config string");
    };
    let Ok(root) = serde_yaml::from_str::<serde_yaml::Value>(&template) else {
        return throw(env, "配置解析失败");
    };
    let proxies = root.get("proxies").and_then(|v| v.as_sequence()).cloned().unwrap_or_default();

    unsafe fn set_text(env: NapiEnv, object: NapiValue, key: *const c_char, text: &str) {
        let mut value = std::ptr::null_mut();
        napi_create_string_utf8(env, text.as_ptr(), text.len(), &mut value);
        napi_set_named_property(env, object, key, value);
    }

    let mut nodes = std::ptr::null_mut();
    napi_create_array_with_length(env, proxies.len(), &mut nodes);
    let mut names: Vec<&str> = Vec::new();
    for (index, proxy) in proxies.iter().enumerate() {
        let Some(proxy) = proxy.as_mapping() else { continue };
        let name = proxy.get("name").and_then(|v| v.as_str()).unwrap_or_default();
        let kind = proxy.get("type").and_then(|v| v.as_str()).unwrap_or_default();
        let server = proxy.get("server").and_then(|v| v.as_str()).unwrap_or_default();
        let port = proxy.get("port").and_then(|v| v.as_u64()).unwrap_or_default();
        let mut node = std::ptr::null_mut();
        napi_create_object(env, &mut node);
        set_text(env, node, c"name".as_ptr(), name);
        set_text(env, node, c"type".as_ptr(), kind);
        set_text(env, node, c"server".as_ptr(), server);
        let mut port_value = std::ptr::null_mut();
        napi_create_int32(env, port as c_int, &mut port_value);
        napi_set_named_property(env, node, c"port".as_ptr(), port_value);
        napi_set_element(env, nodes, index as u32, node);
        names.push(name);
    }

    // 默认节点：第一个手动选择分组里的首个节点，与内核在不指定节点时的选择一致。
    let default = root
        .get("proxy-groups")
        .and_then(|groups| groups.as_sequence())
        .and_then(|groups| {
            groups
                .iter()
                .filter_map(|group| group.as_mapping())
                .find(|group| matches!(group.get("type").and_then(|t| t.as_str()), Some("select")))
                .and_then(|group| group.get("proxies")?.as_sequence())
                .and_then(|members| {
                    members.iter().filter_map(|m| m.as_str()).find(|name| names.contains(name))
                })
        })
        .unwrap_or_else(|| names.first().copied().unwrap_or_default());

    let mut result = std::ptr::null_mut();
    napi_create_object(env, &mut result);
    napi_set_named_property(env, result, c"nodes".as_ptr(), nodes);
    set_text(env, result, c"default".as_ptr(), default);
    result
}

unsafe extern "C" fn merge_config_napi(env: NapiEnv, info: NapiCallbackInfo) -> NapiValue {
    let mut argc = 2usize;
    let mut argv = [std::ptr::null_mut::<c_void>(); 2];
    napi_get_cb_info(env, info, &mut argc, argv.as_mut_ptr(), std::ptr::null_mut(), std::ptr::null_mut());
    if argc < 2 {
        return throw(env, "mergeConfig(base: string, sources: string[]) requires valid arguments");
    }
    let Some(base) = read_string(env, argv[0]) else {
        return throw(env, "mergeConfig(base: string, sources: string[]) requires a base config");
    };
    let mut length = 0u32;
    if napi_get_array_length(env, argv[1], &mut length) != 0 {
        return throw(env, "mergeConfig(base: string, sources: string[]) requires a source array");
    }
    let mut sources: Vec<String> = Vec::with_capacity(length as usize);
    for index in 0..length {
        let mut item = std::ptr::null_mut();
        napi_get_element(env, argv[1], index, &mut item);
        let Some(text) = read_string(env, item) else {
            return throw(env, "mergeConfig(base: string, sources: string[]) requires source strings");
        };
        sources.push(text);
    }
    let text = match merge_config(&base, &sources) {
        Ok(text) => text,
        Err(message) => return throw(env, &message),
    };
    let mut result = std::ptr::null_mut();
    napi_create_string_utf8(env, text.as_ptr(), text.len(), &mut result);
    result
}

unsafe extern "C" fn stop(env: NapiEnv, _info: NapiCallbackInfo) -> NapiValue {
    shutdown();
    let mut result = std::ptr::null_mut();
    napi_get_boolean(env, true, &mut result);
    result
}

unsafe extern "C" fn get_stats(env: NapiEnv, _info: NapiCallbackInfo) -> NapiValue {
    let state = STATE.lock().unwrap();
    let mut obj = std::ptr::null_mut();
    napi_create_object(env, &mut obj);

    let mut running = std::ptr::null_mut();
    napi_get_boolean(env, state.running, &mut running);
    napi_set_named_property(env, obj, c"running".as_ptr(), running);

    let mut error = std::ptr::null_mut();
    let error_text = CString::new(state.error.as_str()).unwrap_or_default();
    napi_create_string_utf8(env, error_text.as_ptr(), usize::MAX, &mut error);
    napi_set_named_property(env, obj, c"error".as_ptr(), error);

    obj
}

unsafe extern "C" fn init(env: NapiEnv, exports: NapiValue) -> NapiValue {
    // 属性位：napi_writable | napi_enumerable | napi_configurable
    const METHOD_ATTRS: c_uint = 0b111;
    let descriptors = [
        (c"listProxies".as_ptr(), list_proxies as unsafe extern "C" fn(NapiEnv, NapiCallbackInfo) -> NapiValue),
        (c"mergeConfig".as_ptr(), merge_config_napi as unsafe extern "C" fn(NapiEnv, NapiCallbackInfo) -> NapiValue),
        (c"start".as_ptr(), start as unsafe extern "C" fn(NapiEnv, NapiCallbackInfo) -> NapiValue),
        (c"stop".as_ptr(), stop as unsafe extern "C" fn(NapiEnv, NapiCallbackInfo) -> NapiValue),
        (c"getStats".as_ptr(), get_stats as unsafe extern "C" fn(NapiEnv, NapiCallbackInfo) -> NapiValue),
    ];

    // 运行时以它传入的 exports 对象作为模块导出，必须在它上面定义方法。
    for (name, method) in descriptors {
        let len = CStr::from_ptr(name).to_bytes().len();
        let mut func = std::ptr::null_mut();
        napi_create_function(env, name, len, Some(method), std::ptr::null_mut(), &mut func);
        napi_set_named_property(env, exports, name, func);
    }
    exports
}

// 模块名需与库名对应：libclash_core.so -> clash_core
static mut MODULE: NapiModule = NapiModule {
    nm_version: 1,
    nm_flags: 0,
    nm_filename: std::ptr::null(),
    nm_register_func: Some(init),
    nm_modname: c"clash_core".as_ptr(),
    nm_priv: std::ptr::null_mut(),
    reserved: [std::ptr::null_mut(); 4],
};

// 库被加载时自动向运行时注册模块，等价于 C 侧的 NAPI_MODULE 宏。
unsafe extern "C" fn register_module() {
    unsafe {
        napi_module_register(std::ptr::addr_of_mut!(MODULE));
    }
    hilog(LOG_INFO, "native module registered");
}

#[used]
#[unsafe(link_section = ".init_array")]
static REGISTER_MODULE: unsafe extern "C" fn() = register_module;
