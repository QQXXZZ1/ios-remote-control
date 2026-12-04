# -*- coding: utf-8 -*-
"""SSH 排查脚本：连接越狱 iPhone，检查 tweak 是否装对位置、文件权限、端口。"""
import sys
import paramiko

HOST = "172.20.238.4"
PORT = 22

# 先试默认密码 alpine，用户名分别试 mobile / root
attempts = [
    ("mobile", "alpine"),
    ("root", "alpine"),
]

def run(client, cmd):
    stdin, stdout, stderr = client.exec_command(cmd, timeout=15)
    out = stdout.read().decode("utf-8", "ignore")
    err = stderr.read().decode("utf-8", "ignore")
    return (out + err).strip()

for user, pwd in attempts:
    try:
        c = paramiko.SSHClient()
        c.set_missing_host_key_policy(paramiko.AutoAddPolicy())
        c.connect(HOST, port=PORT, username=user, password=pwd,
                  timeout=10, allow_agent=False, look_for_keys=False)
        print(f"=== 登录成功: {user}@{HOST} ===")
        print("当前身份:", run(c, "id"))

        cmds = [
            "ls -la /var/jb/Library/MobileSubstrate/DynamicLibraries/ 2>&1",
            "find /var/jb -iname '*iosremote*' 2>/dev/null",
            "find /var/jb -iname '*iOSRemote*' 2>/dev/null",
            "netstat -an 2>/dev/null | grep -E '61000|61001' || echo '(无 61000/61001 端口监听)'",
        ]
        for cmd in cmds:
            print(f"\n$ {cmd}")
            print(run(c, cmd))

        c.close()
        sys.exit(0)
    except Exception as e:
        print(f"[失败] {user}/{pwd}: {e}")

print("\n=== 默认密码 alpine 登录失败 ===")
print("请回忆 Dopamine 越狱时设置的密码，或在手机 Dopamine App 里查看。")
