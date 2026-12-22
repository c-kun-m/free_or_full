#!/usr/bin/env python3
"""Install the packaged simulator app and run DeepSeek or an explicit offline demo."""
import argparse
import json
import os
from pathlib import Path
import platform
import plistlib
import re
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
BUNDLE = 'com.phoneassistant.mobile'


def simulator_environment():
    # The app and the installer never need the desktop model credentials.
    keys = {'DEEPSEEK_API_KEY', 'DS-APIKEY', 'OPENAI_API_KEY', 'GEMINI_API_KEY', 'GOOGLE_API_KEY'}
    return {k: v for k, v in os.environ.items() if k.upper().removeprefix('SIMCTL_CHILD_') not in keys}


def select_device(data, requested):
    choices = []
    for runtime, devices in data['devices'].items():
        version = re.search(r'\.iOS-(\d+)(?:-|$)', runtime)
        if not version or int(version.group(1)) < 18:
            continue
        for device in devices:
            identifier = device.get('deviceTypeIdentifier', '').split('.')[-1]
            if (device.get('state') == 'Booted' and device.get('isAvailable', True)
                    and identifier.startswith('iPhone-')
                    and (requested is None or device['udid'] == requested)):
                choices.append(device['udid'])
    if not choices:
        raise ValueError('请先在 Simulator 里启动一台 iOS 18 或更新系统的 iPhone，检查所选设备编号后重试。')
    if len(choices) != 1:
        raise ValueError('有多台 iPhone 模拟器在运行。请用 --device 选择一个编号。\n' + '\n'.join(choices))
    return choices[0]


def companion_options(args):
    if (args.install_only or args.demo) and (args.deepseek_vision or args.rag_dir or args.research_dir or args.research_index):
        raise ValueError('本地检索、资料库和看图选项只适用于启动 DeepSeek 电脑服务。')
    if args.research_index and not (args.rag_dir and args.research_dir):
        raise ValueError('资料库混合检索需要同时指定 --rag-dir 和 --research-dir。')
    options = ['--deepseek-vision'] if args.deepseek_vision else []
    # The launcher changes directory after installing the app. Resolve both
    # paths before installation and never place them in simctl arguments.
    if args.rag_dir:
        directory = args.rag_dir.expanduser()
        if directory.is_symlink() or not (directory/'py/bin/python').is_file():
            raise ValueError('请先用 scripts/setup_rag.py 准备本机模型，再指定安装目录。')
        options += ['--rag-dir', str(directory.resolve(strict=True))]
    if args.research_dir:
        directory = args.research_dir.expanduser()
        if directory.is_symlink() or not directory.is_dir():
            raise ValueError('请指定本机用于研究的资料目录。')
        options += ['--research-dir', str(directory.resolve(strict=True))]
    if args.research_index:
        options.append('--research-index')
    return options


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--device', help='运行中的 iPhone Simulator UDID')
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--install-only', action='store_true', help='只安装并启动手机应用')
    mode.add_argument('--demo', action='store_true', help='启动离线演示，不访问云端')
    parser.add_argument('--deepseek-vision', action='store_true', help='允许在手机预览并逐次确认后将图片发送给 DeepSeek')
    parser.add_argument('--rag-dir', type=Path, help='本机已验证的 BGE 模型安装目录')
    parser.add_argument('--research-dir', type=Path, help='供研究任务读取的公开资料目录')
    parser.add_argument('--research-index', action='store_true', help='在资料库中额外开放本地混合检索')
    args = parser.parse_args()
    try:
        options = companion_options(args)
    except ValueError as exc:
        parser.error(str(exc))
    if sys.platform != 'darwin' or platform.machine() != 'arm64':
        parser.error('预编译 App 需要 Apple 芯片 Mac 和原生 arm64 终端。')
    archive = ROOT / 'simulator' / 'PhoneAssistant-Simulator.zip'
    if not archive.is_file():
        parser.error('请在已解压的 Mac 体验包内运行。源码版请用 Xcode 编译。')
    binary = ROOT / 'mac' / 'assistant-darwin-arm64'
    if not args.install_only and not (binary.is_file() and os.access(binary, os.X_OK)):
        parser.error('体验包缺少可执行的电脑服务，请检查解压结果。')
    clean = simulator_environment()
    output = subprocess.check_output(['xcrun', 'simctl', 'list', 'devices', 'booted', '-j'], env=clean)
    device = select_device(json.loads(output), args.device)
    with tempfile.TemporaryDirectory(prefix='pa-ios-') as folder:
        subprocess.run(['ditto', '-x', '-k', archive, folder], check=True, env=clean)
        app = Path(folder) / 'PhoneAssistant.app'
        info = plistlib.loads((app / 'Info.plist').read_bytes())
        if (info.get('CFBundleIdentifier') != BUNDLE or
                info.get('CFBundleSupportedPlatforms') != ['iPhoneSimulator']):
            raise ValueError('应用或目标平台不匹配。')
        subprocess.run(['codesign', '--verify', '--strict', app], check=True, env=clean)
        subprocess.run(['xcrun', 'simctl', 'install', device, app], check=True, env=clean)
        subprocess.run(['xcrun', 'simctl', 'launch', '--terminate-running-process', device, BUNDLE], check=True, env=clean)
    if args.install_only:
        return
    os.chdir(ROOT)
    if not args.demo:
        print('电脑默认使用 DeepSeek。配对后在手机确认模型，主动提问会产生 API 费用。仅演示请加 --demo。', flush=True)
        os.execv('/bin/bash', ['bash', 'scripts/start-deepseek.sh', *options])
    print('电脑只启动离线演示。复制下方最后三行，在「配对电脑」中粘贴并核对。按 Ctrl+C 停止。', flush=True)
    os.execve(str(binary), [str(binary), '--demo', '--listen', '127.0.0.1:4319'], clean)


if __name__ == '__main__':
    try:
        main()
    except (ValueError, OSError, subprocess.CalledProcessError, plistlib.InvalidFileException) as exc:
        sys.exit(f'未能启动体验版。{exc}')
