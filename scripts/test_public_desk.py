"""Local-only disposable relay for native client integration tests."""
import asyncio
import os
from pathlib import Path
import secrets
import sys

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0,str(ROOT/"services/calls"))
from server import Room, serve

async def main():
    users={k:dict(side=k, token=secrets.token_hex(20)) for k in "ab"}
    r=Room(dict(devices=users))
    async with serve(r.client,"127.0.0.1",0,max_size=200000,compression=None,origins=[None]) as listener:
        url="ws://127.0.0.1:%d/workspace"%listener.sockets[0].getsockname()[1]
        env=dict(os.environ,DESK_URL=url,DESK_A=users["a"]["token"],DESK_B=users["b"]["token"])
        proc=await asyncio.create_subprocess_exec("swift","test","-j","4","--filter","PublicDeskTests|DeskSyncTests|LocalDeskTests",
            cwd=ROOT/"native/macos/AURUMIV",env=env)
        return await proc.wait()

if __name__=="__main__":
    sys.exit(asyncio.run(main()))
