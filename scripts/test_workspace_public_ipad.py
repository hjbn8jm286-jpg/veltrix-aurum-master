"""Check real-device collaboration using two provisioned devices and throwaway files."""
from pathlib import Path
import tempfile, time, subprocess, os, argparse
from test_device_sync import ROOT,build_and_sign_ipad_app,sign

def main():
    parser=argparse.ArgumentParser()
    parser.add_argument("--device",required=True)
    parser.add_argument("--profile",type=Path,required=True)
    parser.add_argument("--reuse",type=Path)
    args=parser.parse_args()
    bundle="com.veltrix.aurumiv.publicdesk100"
    tokens=[os.environ.pop(k) for k in ("DESK_MAC","DESK_PAD")]
    def run(command,action,*values,**options):
        subprocess.run(["xcrun","devicectl","device",command,action,"--device",args.device,*values],check=True,timeout=90,**options)
    with tempfile.TemporaryDirectory() as tmp:
        app=args.reuse or Path(tmp)/"PublicTest.app"
        if not args.reuse:
            build_and_sign_ipad_app(unsigned_output=app,public_test=True)
            sign(app,args.profile,args.device,bundle)
        import plistlib
        if plistlib.loads((app/"Info.plist").read_bytes())["CFBundleIdentifier"] != bundle:
            raise ValueError("Expected dedicated public workspace fixture")
        run("install","app",app)
        host=None
        try:
            host=subprocess.Popen(["swift","test","-j","4","--filter","DeskPublicPeerTests"],cwd=ROOT/"native/macos/AURUMIV",
                env=dict(os.environ,QA_FOLDER=tmp,QA_DEVICE=tokens[0]))
            invite=Path(tmp)/"invite"
            for _ in range(1200):
                if invite.exists():break
                if host.poll() is not None:raise RuntimeError("Host failed")
                time.sleep(.1)
            run("process","launch","--terminate-existing",bundle,env=dict(os.environ,
                DEVICECTL_CHILD_QA_INVITE=invite.read_text(),DEVICECTL_CHILD_QA_DEVICE=tokens[1]))
            if host.wait(timeout=190):raise RuntimeError("Peer test failed")
        finally:
            if host and host.poll() is None:
                host.terminate()
                host.wait(timeout=15)
            run("uninstall","app",bundle)

if __name__=="__main__":
    main()
