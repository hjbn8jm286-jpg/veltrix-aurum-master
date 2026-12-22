"""Ephemeral, synthetic-only test. Use --device after installing MirrorProbe."""
import argparse
import tempfile
import ssl
import base64
import asyncio
import os
import secrets
import subprocess
import sys
from pathlib import Path
from websockets.asyncio.server import serve
sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from services.calls.server import Room


async def run(args):
    host = '127.0.0.1'
    if args.device:
        host = subprocess.check_output(['ipconfig','getifaddr','en0'],text=True).strip()
    devices={s:{'side':s[0],'token':secrets.token_urlsafe(32)} for s in ('a1','b1','a2')}
    room=Room({'devices':devices})
    with tempfile.TemporaryDirectory() as folder:
        key, cert = Path(folder)/'server.key', Path(folder)/'server.crt'
        subprocess.run(['openssl','req','-x509','-newkey','rsa:2048','-nodes','-days','1',
                        '-subj','/CN=aurum-lab','-addext','subjectAltName=IP:'+host,
                        '-addext','extendedKeyUsage=serverAuth','-keyout',key,'-out',cert],
                       check=True,capture_output=True)
        context=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(cert,key)
        anchor=base64.b64encode(ssl.PEM_cert_to_DER_cert(cert.read_text())).decode()
    async with serve(room.client,host,0,ssl=context,compression=None,origins=[None],max_size=200000) as server:
        env=dict(AURUM_LAB_CERT=anchor,AURUM_LAB_URL='wss://%s:%s'%(host,server.sockets[0].getsockname()[1]),
                 AURUM_LAB_SESSION=secrets.token_hex(32),AURUM_CONTINUUM_LOOPBACK='1')
        if args.device:
            launch=dict(os.environ,**{'DEVICECTL_CHILD_'+k:v for k,v in env.items()},
                        DEVICECTL_CHILD_AURUM_LAB_C=devices['a2']['token'])
            proc=await asyncio.create_subprocess_exec('xcrun','devicectl','device','process','launch',
                        '--device',args.device,'--terminate-existing','com.veltrix.aurumiv.mirrorprobe',
                        env=launch,stdout=asyncio.subprocess.DEVNULL)
            if await proc.wait():
                raise RuntimeError('probe launch failed')
            for _ in range(600):
                if 'a2' in room.sockets:
                    break
                await asyncio.sleep(.1)
            else:
                raise RuntimeError('tablet did not connect')
        else:
            env['AURUM_LAB_C']=devices['a2']['token']
        env.update(AURUM_LAB_A=devices['a1']['token'],AURUM_LAB_B=devices['b1']['token'])
        proc=await asyncio.create_subprocess_exec(args.binary,env=dict(os.environ,**env))
        try:
            if await asyncio.wait_for(proc.wait(),90):
                raise RuntimeError('call failed')
        finally:
            if proc.returncode is None:
                proc.kill()
                await proc.wait()


if __name__=='__main__':
    parser=argparse.ArgumentParser()
    parser.add_argument('binary')
    parser.add_argument('--device')
    asyncio.run(run(parser.parse_args()))
