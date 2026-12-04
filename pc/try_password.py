# -*- coding: utf-8 -*-
"""
iOS SSH 密码验证工具
用法：py -3.13 try_password.py
连续输入你想试的密码，错误会继续让你试，正确后自动检查 tweak 状态。
输入 q / quit / exit 退出。
"""
import paramiko
import getpass

HOST = '172.20.238.4'
# Dopamine 是 rootless 越狱，SSH 登录用户是 mobile（root 账户已被锁定，见 master.passwd 的 '!'）
USER = 'mobile'


def test(pwd):
    """尝试用 pwd 连接，返回 client 或 None（密码错）或 'err'（网络问题）"""
    c = paramiko.SSHClient()
    c.set_missing_host_key_policy(paramiko.AutoAddPolicy())
    try:
        c.connect(HOST, username=USER, password=pwd,
                  timeout=6, banner_timeout=6, auth_timeout=6)
        return c
    except paramiko.AuthenticationException:
        return None
    except Exception as e:
        print('  [连接异常] %s' % e)
        return 'err'
    return None


def check_tweak(c):
    """连上后自动检查 iOSRemote tweak 是否正常"""
    print('\n--- 正在检查 iOSRemote tweak 状态 ---')
    items = [
        ('dylib 文件是否装对位置',
         'ls -la /var/jb/Library/MobileSubstrate/DynamicLibraries/ 2>/dev/null | grep -i iosremote'),
        ('filter plist 是否存在',
         'ls -la /var/jb/Library/MobileSubstrate/DynamicLibraries/*.plist 2>/dev/null | grep -i iosremote'),
        ('61000/61001 端口是否监听',
         'netstat -an 2>/dev/null | grep -E "61000|61001"'),
    ]
    for name, cmd in items:
        try:
            _, stdout, stderr = c.exec_command(cmd, timeout=10)
            out = stdout.read().decode('utf-8', 'ignore').strip()
            err = stderr.read().decode('utf-8', 'ignore').strip()
            print('\n[%s]' % name)
            print(out if out else '  (无输出)')
            if err:
                print('  stderr:', err)
        except Exception as e:
            print('\n[%s] 执行失败: %s' % (name, e))


def main():
    print('=' * 46)
    print('   iOS SSH 密码验证工具')
    print('=' * 46)
    print('目标: %s@%s' % (USER, HOST))
    print('连续输入你想试的密码，错了继续试，对了自动检查。')
    print('输入 q / quit / exit 退出。')
    print('=' * 46)

    while True:
        try:
            pwd = getpass.getpass('\n请输入密码（输 q 退出）: ')
        except (EOFError, KeyboardInterrupt):
            print('\n已退出')
            break

        if pwd.lower() in ('q', 'quit', 'exit'):
            print('已退出')
            break
        if not pwd.strip():
            continue

        c = test(pwd)
        if c == 'err':
            print('网络或连接问题：请确认手机和电脑在同一 WiFi，且 OpenSSH 已安装。')
            continue
        if c is not None:
            print('>>> 密码正确！')
            check_tweak(c)
            c.close()
            print('\n验证完成。')
            break
        else:
            print('>>> 密码错误，再试一个（或输入 q 退出）。')

    print('程序结束。')


if __name__ == '__main__':
    main()
