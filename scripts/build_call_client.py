"""Build a separate AURUM iPad development app with a matching developer profile."""
import argparse
from pathlib import Path
from test_device_sync import build_and_sign_ipad_app, sign, BUNDLE

if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument('--device',required=True)
    parser.add_argument('--profile',required=True,type=Path)
    parser.add_argument('--bundle',required=True)
    parser.add_argument('--output',required=True,type=Path)
    args = parser.parse_args()
    if args.bundle == BUNDLE or args.output.suffix != '.app' or args.output.exists():
        parser.error("Use a separate client identifier and a new .app path")
    build_and_sign_ipad_app(unsigned_output=args.output)
    sign(args.output,args.profile,args.device,args.bundle)
