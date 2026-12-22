"""Single private pair, independently provisioned devices. No plaintext media."""
import argparse
import re
import base64
import hmac
import asyncio
import json
import os
import secrets
import ssl
import time
import uuid
from pathlib import Path
from websockets.asyncio.server import serve
from websockets.exceptions import ConnectionClosed


class DatagramRelay(asyncio.DatagramProtocol):
    """One active pair. Forward only call-bound authenticated opaque fragments."""
    def __init__(self):
        self.routes = {}
        self.transport = None

    def connection_made(self, transport):
        self.transport = transport

    def issue(self, raw=None):
        raw = secrets.token_bytes(40) if raw is None else raw
        if len(raw) != 40 or raw[:8] in self.routes:
            raise ValueError('Invalid route')
        route, key = raw[:8], raw[8:]
        self.routes[route] = dict(key=key, addr=None, high=-1, seen=set(),
                                  credit=64000, updated=time.monotonic(), active=0, tx=0)
        return base64.b64encode(route + key).decode()

    def send(self, tag, dst, payload, addr):
        dst['tx'] += 1
        message = tag + dst['tx'].to_bytes(8,'big') + payload
        mac = hmac.digest(dst['key'], b'D'+message, 'sha256')
        self.transport.sendto(message+mac,addr)

    def datagram_received(self, packet, addr):
        if not 50 <= len(packet) <= 1200 or len(self.routes) != 2:
            return
        tag = packet[:8]
        src = self.routes.get(tag)
        if src is None:
            return
        body = packet[:-32]
        if not hmac.compare_digest(packet[-32:], hmac.digest(src['key'], b'U'+body, 'sha256')):
            return
        seq = int.from_bytes(body[8:16], 'big')
        if seq <= src['high']-128 or seq in src['seen']:
            return
        now = time.monotonic()
        src['credit'] = min(64000, src['credit'] + (now-src['updated'])*375000)
        src['updated'] = now
        if src['credit'] < len(packet):
            return
        src['credit'] -= len(packet)
        latest = seq > src['high']
        src['high'] = max(src['high'], seq)
        src['seen'].add(seq)
        if len(src['seen']) > 192:
            src['seen'] = {n for n in src['seen'] if n > src['high']-128}
        # A signed request alone does not demonstrate ownership of a return address.
        if src['addr'] != addr or now-src['active'] >= 5:
            candidate, challenge, issued = src.get('check',(None,None,-10))
            if candidate == addr and now-issued < 3 and hmac.compare_digest(body[16:],challenge):
                src.update(addr=addr,active=now)
                src.pop('check',None)
            elif latest and now-issued >= 1.5:
                challenge = bytes([3])+secrets.token_bytes(16)
                src['check'] = (addr,challenge,now)
                self.send(tag,src,challenge,addr)
            return
        if body[16] not in (0,1,2):
            return
        if latest:
            src['active'] = now
        other = next(k for k in self.routes if k != tag)
        dst = self.routes[other]
        if dst['addr'] and now-dst['active'] < 5:
            self.send(other,dst,body[16:],dst['addr'])


class Room:
    def __init__(self, config):
        self.users = config['devices']
        self.desk_rooms = {}
        self.desk_devices = set()
        self.sockets = {}
        self.ring = self.pending = self.live = None
        self.confirmed = set()
        self.lock = asyncio.Lock()
        self.cooldown = {}
        self.push = config.get('push')
        self.tokens = {}
        self.turn = config.get("turn")
        self.rtc = set()
        self.resumable = set()
        self.absent = {}
        self.udp = DatagramRelay()
        self.tasks = set()
        self.nodes = {}
        self.edges = {}
        used = {d['token'] for d in self.users.values()}
        for host, token in config.get('edges',{}).items():
            if (not re.fullmatch(r'[A-Za-z0-9.-]{1,253}',host) or token in used
                    or not re.fullmatch(r'[A-Za-z0-9_-]{43,100}',token) or len(self.nodes) >= 3):
                raise ValueError('Invalid edge configuration')
            self.nodes[host] = token
            used.add(token)

    async def edge_session(self, host, ws):
        if host in self.edges:
            return
        changed = asyncio.Event()
        state = dict(tickets=[],changed=changed)
        self.edges[host] = state
        try:
            while True:
                changed.clear()
                await asyncio.wait_for(ws.send(json.dumps(state['tickets'])),2)
                try:
                    await asyncio.wait_for(changed.wait(),3)
                except TimeoutError:
                    pass
        finally:
            self.edges.pop(host,None)

    def reset_routes(self):
        self.udp.routes.clear()
        for state in self.edges.values():
            state['tickets'] = []
            state['changed'].set()

    def allocate_edges(self):
        grants = [[],[]]
        for host,state in self.edges.items():
            tickets = [base64.b64encode(secrets.token_bytes(40)).decode() for _ in range(2)]
            state['tickets'] = tickets
            state['changed'].set()
            for index,ticket in enumerate(tickets):
                grants[index].append(dict(host=host,ticket=ticket))
        return grants

    def spawn(self, task):
        t = asyncio.create_task(task)
        self.tasks.add(t)
        t.add_done_callback(self.tasks.discard)

    async def notify(self, names, text):
        for name in names:
            ws = self.sockets.get(name)
            if ws:
                try:
                    await asyncio.wait_for(ws.send(text), 2)
                except (ConnectionClosed, TimeoutError):
                    self.spawn(ws.close())

    async def wake(self, name, call):
        if not self.push or name not in self.tokens:
            return
        import httpx
        token = self.tokens[name]
        p = self.push
        host = 'api.sandbox.push.apple.com' if p.get('sandbox') else 'api.push.apple.com'
        try:
            ctx = ssl.create_default_context()
            ctx.load_cert_chain(p['certificate'], p['key'])
            async with httpx.AsyncClient(http2=True, verify=ctx, timeout=5, trust_env=False) as client:
                result = await client.post('https://'+host+'/3/device/'+token,
                    headers={'apns-push-type':'voip','apns-topic':p['bundle']+'.voip',
                             'apns-expiration':'0','apns-priority':'10'},
                    json={'aps':{},'call':call, 'expires':int(time.time())+25})
                # Never evict a replacement registered while APNs was in flight.
                if result.status_code == 410 and self.tokens.get(name) == token:
                    self.tokens.pop(name, None)
                if result.status_code != 200:
                    print('APNs rejected', result.status_code, flush=True)
        except (OSError, httpx.HTTPError):
            print('APNs transport error', flush=True)

    async def abort(self):
        if self.pending:
            old, self.pending = self.pending, None
            await self.notify(set(old[1:]) | (set(self.live[1:]) if self.live else set()), 'abort '+old[0])
        if self.ring:
            old, self.ring = self.ring, None
            await self.notify(old[1:], 'cancel '+old[0])
        self.confirmed.clear()

    async def timeout(self, call, seconds):
        await asyncio.sleep(seconds)
        async with self.lock:
            if (self.ring and self.ring[0] == call) or (self.pending and self.pending[0] == call):
                await self.abort()

    async def hangup(self, name):
        if self.live and name in self.live[1:]:
            self.reset_routes()
            self.resumable.clear()
            self.absent.clear()
            old,self.live = self.live,None
            await self.abort()
            await self.notify(old[1:], 'end '+old[0])
        elif any(group and name in group[1:] for group in [self.pending,self.ring]):
            await self.abort()

    async def handle(self, name, data):
        if isinstance(data, bytes):
            if len(data) <= 37 or data[0] not in (0,1):
                return
            group = self.pending
            if group and name in group[1:] and group[0].encode() == data[1:37]:
                await self.notify([group[1] if group[2] == name else group[2]],data)
            return
        if len(data)>512:
            return
        cmd,_,arg = data.partition(' ')
        if cmd == 'hold':
            if self.live and self.live[0] == arg and name in self.live[1:]:
                self.resumable.add(name)
                await self.notify([name], 'resumable '+arg)
        elif cmd == 'rtc':
            if not self.turn or not self.live or arg != self.live[0] or name not in self.live[1:]:
                return
            if name in self.rtc:
                return
            self.rtc.add(name)
            if len(self.rtc) == 2:
                grants = self.allocate_edges()
                for index,peer in enumerate(self.live[1:]):
                    # coturn REST credentials are unique per endpoint and expire.
                    user = str(int(time.time()) + 14400) + ":" + secrets.token_hex(12)
                    password = base64.b64encode(hmac.digest(self.turn['secret'].encode(),user.encode(),'sha1')).decode()
                    ice = dict(id=arg,offer=index==0,host=self.turn['host'],user=user,password=password)
                    if grants[index]:
                        ice["edges"] = grants[index]
                    if self.udp.transport is not None:
                        ice['datagram'] = self.udp.issue()
                    await self.notify([peer],'ice '+json.dumps(ice,separators=(',',':')))
        elif cmd=='token':
            if 2 <= len(arg) <= 506 and len(arg)%2 == 0 and all(c in '0123456789abcdef' for c in arg):
                self.tokens[name]=arg
            elif arg=='clear':
                self.tokens.pop(name,None)
        elif cmd in ('dial','move'):
            move = cmd=='move'
            if self.absent or self.pending or self.ring or bool(self.live)!=move or (move and name not in self.live[1:]):
                return await self.notify([name],'busy')
            if time.monotonic()<self.cooldown.get((name,cmd),0):
                return await self.notify([name],'busy')
            targets=[n for n,d in self.users.items() if n!=name and
                     (d['side']==self.users[name]['side'])==move]
            if not targets:
                return await self.notify([name],'unavailable')
            call=str(uuid.uuid4())
            self.cooldown[name,cmd]=time.monotonic()+3
            self.ring=(call,name,*targets)
            self.spawn(self.timeout(call,30))
            await self.notify([name],'waiting '+call)
            await self.notify(targets,('transfer ' if move else 'ring ')+call)
            for target in targets:
                self.spawn(self.wake(target,call))
        elif cmd=='accept' and self.ring and self.ring[0]==arg and name in self.ring[2:]:
            _,source,*targets=self.ring
            self.ring=None
            other=next(n for n in self.live[1:] if n!=source) if self.live else source
            await self.notify([n for n in targets if n!=name],'cancel '+arg)
            self.pending=(arg,other,name)
            self.confirmed.clear()
            self.spawn(self.timeout(arg,10))
            await self.notify([name,other],'prepare '+arg)
        elif cmd=='ready' and self.pending and self.pending[0]==arg and name in self.pending[1:]:
            self.confirmed.add(name)
            if len(self.confirmed)==2:
                old,self.live,self.pending=self.live,self.pending,None
                self.reset_routes()
                self.resumable.clear()
                self.absent.clear()
                self.rtc.clear()
                await self.notify(self.live[1:],'commit '+arg)
                if old:
                    await self.notify(set(old[1:])-set(self.live[1:]),'moved '+old[0])
        elif cmd=='reject' and self.ring and self.ring[0]==arg and name in self.ring[1:]:
            await self.abort()
        elif cmd=='end':
            await self.hangup(name)

    async def expire_resume(self, name, marker, delay=30):
        await asyncio.sleep(delay)
        async with self.lock:
            if self.absent.get(name) is marker:
                await self.hangup(name)

    async def workspace(self, ws, login):
        # A separate authenticated two-device channel. No storage, no calls.
        parts = login.split(' ')
        if len(parts) != 3 or not re.fullmatch('[0-9a-f]{64}', parts[1]):
            return
        room = parts[1]
        device = next((n for n,d in self.users.items()
                       if secrets.compare_digest(d['token'],parts[2])), None)
        if not device or device in self.desk_devices:
            return
        peers = self.desk_rooms.setdefault(room, {})
        if len(peers) >= 2:
            return
        self.desk_devices.add(device)
        peers[device] = ws
        try:
            if len(peers) == 2:
                for socket in list(peers.values()):
                    await asyncio.wait_for(socket.send('ready'), 5)
            else:
                await ws.send('waiting')
            window, total = time.monotonic(), 0
            async for frame in ws:
                if not isinstance(frame, bytes) or not 0 < len(frame) <= 131072 or len(peers) != 2:
                    return
                if time.monotonic() - window > 10:
                    window, total = time.monotonic(), 0
                total += len(frame)
                if total > 64*1024*1024:
                    return
                peer = next(s for s in peers.values() if s is not ws)
                await asyncio.wait_for(peer.send(frame), 10)
        except (ConnectionClosed, asyncio.TimeoutError):
            pass
        finally:
            self.desk_devices.discard(device)
            peers.pop(device, None)
            if self.desk_rooms.get(room) is peers:
                self.desk_rooms.pop(room, None)
            for other in list(peers.values()):
                await other.close(code=1001)

    async def client(self, ws):
        name=None
        try:
            login=await asyncio.wait_for(ws.recv(),5)
            if not isinstance(login,str) or len(login)>180 or not login.isascii():
                return
            if login.startswith('desk1 '):
                await self.workspace(ws,login)
                return
            if login.startswith('edge '):
                for host, token in self.nodes.items():
                    if secrets.compare_digest(token,login[5:]):
                        await self.edge_session(host,ws)
                        break
                return
            resume = None
            if login.startswith('resume ') and login[43:44] == ' ':
                resume, login = login[7:43], login[44:]
            name=next((n for n,d in self.users.items() if secrets.compare_digest(d['token'],login)),None)
            if not name:
                return
            async with self.lock:
                if resume is not None:
                    if (name not in self.resumable or not self.live or self.live[0] != resume
                            or self.ring or self.pending):
                        return
                    # A route change can strand the old TCP socket until ping timeout.
                    # Only the authenticated participant in this call can replace it.
                    old = self.sockets.get(name)
                    if old is not None:
                        self.spawn(old.close())
                    self.absent.pop(name, None)
                elif name in self.sockets:
                    return
                elif name in self.absent:
                    # A new process cannot recover the previous media state.
                    await self.hangup(name)
                self.sockets[name]=ws
                await self.notify([name],'resumed '+resume if resume else 'online')
                if self.ring and name in self.ring[2:]:
                    await self.notify([name],('transfer ' if self.live else 'ring ')+self.ring[0])
            async for message in ws:
                # One reader per socket. Snapshot live routing under the lock,
                # but never hold it while a slow receiver drains media.
                if isinstance(message, bytes) and message[:1] == b'\x02':
                    async with self.lock:
                        if self.sockets.get(name) is not ws:
                            return
                        group = self.live
                        if (not group or name not in group[1:] or len(message) <= 37
                                or message[1:37] != group[0].encode()):
                            continue
                        target = self.sockets.get(group[1] if group[2] == name else group[2])
                    if target is not None:
                        try:
                            await asyncio.wait_for(target.send(message), 2)
                        except (ConnectionClosed, TimeoutError):
                            self.spawn(target.close())
                else:
                    async with self.lock:
                        if self.sockets.get(name) is not ws:
                            return
                        await self.handle(name,message)
        except (ConnectionClosed,TimeoutError):
            pass
        finally:
            async with self.lock:
                if self.sockets.get(name) is ws:
                    self.sockets.pop(name)
                    if (name in self.resumable and self.live and name in self.live[1:]
                            and not self.pending and not self.ring and ws.close_code != 1000):
                        marker = self.absent[name] = object()
                        self.spawn(self.expire_resume(name, marker))
                    elif not self.ring or name not in self.ring[2:]:
                        await self.hangup(name)


async def edge_control(ws, token, relay):
    previous = None
    try:
        await ws.send('edge '+token)
        while True:
            tickets = json.loads(await asyncio.wait_for(ws.recv(),9))
            if not isinstance(tickets,list) or len(tickets) not in (0,2):
                raise ValueError('Invalid edge lease')
            if previous != tickets:
                relay.routes.clear()
                for ticket in tickets:
                    relay.issue(base64.b64decode(ticket,validate=True))
                previous = tickets
    finally:
        relay.routes.clear()


async def run_edge(config, bind):
    from websockets.asyncio.client import connect
    url = config['control']
    if not url.startswith('wss://'):
        raise ValueError('TLS required')
    transport, relay = await asyncio.get_running_loop().create_datagram_endpoint(
        DatagramRelay,local_addr=(bind,49191))
    try:
        while True:
            try:
                async with connect(url,proxy=None,compression=None,max_size=1024,
                                   open_timeout=6,close_timeout=2) as ws:
                    await edge_control(ws,config['token'],relay)
            except (ConnectionClosed,OSError,TimeoutError,ValueError):
                pass
            await asyncio.sleep(3)
    finally:
        transport.close()


async def main():
    p=argparse.ArgumentParser()
    p.add_argument('config',type=Path)
    p.add_argument('--init',action='store_true')
    p.add_argument('--bind',default='127.0.0.1')
    p.add_argument('--port',type=int,default=9443)
    p.add_argument('--edge',action='store_true')
    p.add_argument('--udp',action='store_true')
    p.add_argument('--cert')
    p.add_argument('--key')
    a=p.parse_args()
    if a.init:
        with os.fdopen(os.open(a.config,os.O_WRONLY|os.O_EXCL|os.O_CREAT,0o600),'w') as f:
            json.dump({'devices':{name:{'side':name[0],'token':secrets.token_urlsafe(32)}
                    for name in ['a_mac','a_tablet','b_mac','b_tablet']}},f,indent=2)
        return
    config=json.loads(a.config.read_text())
    if a.edge:
        return await run_edge(config,a.bind)
    entries = list(config['devices'].values())
    tokens = [d['token'] for d in entries]
    if ({d['side'] for d in entries} != {'a','b'} or len(tokens) != len(set(tokens)) or
            any(not t.isascii() or not 32 <= len(t) <= 128 for t in tokens)):
        p.error('Provide two sides with unique device credentials')
    if not a.cert or not a.key:
        p.error('Specify --cert and --key for WSS')
    ctx=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version=ssl.TLSVersion.TLSv1_2
    ctx.load_cert_chain(a.cert,a.key)
    room = Room(config)
    if a.udp:
        await asyncio.get_running_loop().create_datagram_endpoint(
            lambda:room.udp,local_addr=(a.bind,49191))
    async with serve(room.client,a.bind,a.port,ssl=ctx,compression=None,
                     max_size=200000,max_queue=4,write_limit=16384,open_timeout=6,ping_interval=15,origins=[None]) as server:
        print('listening',server.sockets[0].getsockname()[1],flush=True)
        await server.serve_forever()


if __name__=='__main__':
    asyncio.run(main())
