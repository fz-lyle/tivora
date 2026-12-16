#!/usr/bin/env python3
"""生成本应用自带的内核配置（entry/src/main/resources/rawfile/config.yaml）。

配置只包含通用设置、分流规则和空的节点分组，不包含任何节点，节点由用户在应用里导入。
规则取自本机的 Clash Verge 当前订阅；IP 归属地与域名集合数据库也从它那里复制。

用法：python3 scripts/import-verge-profile.py
"""
import os
import shutil
import sys

import yaml

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUTPUT = os.path.join(ROOT, 'entry/src/main/resources/rawfile/config.yaml')
GEO_DATABASE_FILE = 'Country.mmdb'
DOMAIN_DATABASE_FILE = 'geosite.dat'
VERGE_DIR = os.path.expanduser(
    '~/Library/Application Support/io.github.clash-verge-rev.clash-verge-rev')


def main():
    with open(os.path.join(VERGE_DIR, 'profiles.yaml'), encoding='utf-8') as f:
        profiles = yaml.safe_load(f)
    current = next(item for item in profiles['items'] if item['uid'] == profiles['current'])
    with open(os.path.join(VERGE_DIR, 'profiles', current['file']), encoding='utf-8') as f:
        source = yaml.safe_load(f)

    # 应用不再自带节点，只保留两个分组：走节点的和直连的。
    proxy_group = '⚓ 节点选择'
    direct_group = '🚀 直连'
    groups = [
        {'name': proxy_group, 'type': 'select', 'proxies': []},
        {'name': direct_group, 'type': 'select', 'proxies': ['DIRECT']},
    ]

    # 进程名规则在鸿蒙上始终不匹配，去掉；指向其他分组的规则没有对应的分组，也去掉。
    # GEOIP 与 GEOSITE 规则依赖下面释放的两个数据库。
    rules = []
    for rule in source.get('rules') or []:
        rule_type = rule.split(',')[0].strip()
        target = rule.split(',')[-2 if rule.rstrip().endswith('no-resolve') else -1].strip()
        if rule_type in ('PROCESS-NAME', 'PROCESS-PATH') \
                or target not in (proxy_group, direct_group, 'DIRECT', 'REJECT'):
            continue
        # 有映射的 Fake-IP 已在分流前还原为域名，剩余地址不能直接拨号。
        if rule.startswith('IP-CIDR,198.18.0.0/16,'):
            rule = 'IP-CIDR,198.18.0.0/16,REJECT,no-resolve'
        rules.append(rule)
    if not rules or not rules[-1].startswith('MATCH'):
        rules.append('MATCH,DIRECT')

    # 订阅里没有按域名集合分流的规则，补上常用的几条。它们依赖随安装包发布的域名集合数据库，
    # 放在订阅的精确规则之后、GEOIP 之前。
    geosite_rules = [
        f'GEOSITE,private,{direct_group}',
        f'GEOSITE,cn,{direct_group}',
        f'GEOSITE,geolocation-!cn,{proxy_group}',
    ]
    position = next((i for i, rule in enumerate(rules) if rule.startswith('GEOIP')), len(rules))
    rules[position:position] = geosite_rules

    dns = source.get('dns') or {}
    config = {
        'mode': 'rule',
        'log-level': 'info',
        # IP 归属地数据库放在内核的工作目录下。
        'mmdb': GEO_DATABASE_FILE,
        'geosite': DOMAIN_DATABASE_FILE,
        'ipv6': False,
        'allow-lan': False,
        # 设备和路由由原生模块与系统注入；这里只声明劫持所有发往 53 端口的域名查询。
        'tun': {'dns-hijack': ['any:53']},
        'dns': {
            'enable': True,
            'ipv6': False,
            'enhanced-mode': dns.get('enhanced-mode', 'fake-ip'),
            'use-hosts': True,
            'default-nameserver': dns.get('default-nameserver', ['223.5.5.5', '119.29.29.29']),
            # 节点域名单独解析，UDP 丢包时可走 TCP，不依赖节点自身。
            'proxy-server-nameserver': ['223.5.5.5', '119.29.29.29', 'tcp://223.5.5.5', 'tcp://119.29.29.29'],
            'nameserver': dns.get('nameserver', ['223.5.5.5', '119.29.29.29']),
        },
        'proxy-groups': groups,
        'rules': rules,
    }

    header = '# 由 scripts/import-verge-profile.py 生成，请勿手工修改。不含节点，节点由用户在应用里导入。\n'
    with open(OUTPUT, 'w', encoding='utf-8') as f:
        f.write(header)
        yaml.safe_dump(config, f, allow_unicode=True, sort_keys=False, default_flow_style=False)
    print(f'wrote {OUTPUT}: {len(groups)} groups, {len(rules)} rules')

    # IP 归属地数据库随安装包发布。Clash Verge 自带的那份格式与内核要求的相同。
    geo_database = os.path.join(ROOT, 'entry/src/main/resources/rawfile', GEO_DATABASE_FILE)
    for name in (GEO_DATABASE_FILE, DOMAIN_DATABASE_FILE):
        shutil.copyfile(os.path.join(VERGE_DIR, name), os.path.join(os.path.dirname(geo_database), name))
    print('copied geo databases')


if __name__ == '__main__':
    sys.exit(main())
