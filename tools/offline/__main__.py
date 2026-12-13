"""Offline deployment to this Linux host only. No SSH, downloads or embedded commands."""

import argparse
import json
import os
import sys


def arguments():
    parser = argparse.ArgumentParser(description="ReleaseDeck 单机离线安装。请先独立核对工具和安装单摘要。")
    parser.add_argument("action", choices=["status", "preflight", "deploy", "rollback-preview", "rollback"])
    parser.add_argument("--plan", required=True, help="本机专用离线安装单")
    parser.add_argument("--sha256", required=True, help="通过独立可信渠道取得的安装单完整摘要")
    parser.add_argument("--bundle", required=True, help="匹配的 .rdbundle 项目包")
    parser.add_argument("--review", help="同机预检或回退预览返回的 review 审核码")
    parser.add_argument("--confirm", help="完整目标名称，例如 生产 · 深圳")
    return parser.parse_args()


def main():
    args = arguments()
    if not sys.platform.startswith("linux") or sys.version_info < (3, 9) or not sys.flags.isolated:
        raise SystemExit("请在 Linux 上使用 Python 3.9+，以 python3 -I 运行已核对来源的安装工具")
    os.umask(0o077)
    os.environ["PATH"] = "/usr/bin:/bin"
    from pathlib import Path
    from bundle import Bundle
    from plan import Refused, check, read_plan, validate
    from deploy import run, outcome
    result = {"ok": False, "action": args.action}
    try:
        check(os.getuid() == os.geteuid() != 0, "请用普通部署账号执行，禁止提权")
        if args.action in ("deploy", "rollback"):
            check(args.confirm and args.review, "变更前须提供预检审核码和完整目标名称")
        else:
            check(args.confirm is None and args.review is None, "只读操作不接受提交参数")
        data = read_plan(Path(args.plan), args.sha256)
        with Bundle(Path(args.bundle)) as bundle:
            items = validate(data, bundle)
            run(args, data, bundle, items, result)
        result["ok"] = True
    except Refused as exc:
        result["error"] = str(exc)
    except (ValueError, TypeError, KeyError, UnicodeError, RecursionError):
        result["error"] = "项目包、安装单或状态文件格式异常，未能通过校验"
    except OSError:
        result["error"] = "请检查文件是否存在、目录类型、权限和可用空间"
    except (Exception, KeyboardInterrupt):
        result["error"] = "执行中断，请按原安装单运行 status 核对，勿重复提交"
    if "steps" in result:
        result["outcome"] = outcome(result["steps"])
    sys.stdout.buffer.write((json.dumps(result, ensure_ascii=False, indent=2) + "\n").encode("utf-8"))
    return 0 if result["ok"] else 1


if __name__ == "__main__":
    sys.exit(main())
