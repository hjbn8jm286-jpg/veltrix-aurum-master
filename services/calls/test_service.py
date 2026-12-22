import base64
import asyncio
import json
import time
from unittest.mock import AsyncMock, patch
import secrets
import ssl
import subprocess
import tempfile
import unittest
from pathlib import Path
from websockets.asyncio.client import connect
from websockets.asyncio.server import serve
from websockets.exceptions import ConnectionClosed
from server import Room


class TestUDP(unittest.TestCase):
    def test_forwarding_and_expiry(self):
        import hmac,base64
        from unittest.mock import Mock
        from server import DatagramRelay
        relay = DatagramRelay()
        wire = Mock()
        relay.connection_made(wire)
        a,b = [base64.b64decode(relay.issue()) for _ in range(2)]
        def packet(user,n,value):
            body = user[:8]+n.to_bytes(8,'big')+value
            return body+hmac.digest(user[8:],b'U'+body,'sha256')
        for port,user in enumerate((a,b),1):
            addr = ('127.0.0.1',port)
            relay.datagram_received(packet(user,1,bytes([0,1])),addr)
            challenge, target = wire.sendto.call_args.args
            self.assertEqual(target,addr)
            self.assertEqual(challenge[16],3)
            self.assertIsNone(relay.routes[user[:8]]['addr'])
            relay.datagram_received(packet(user,2,challenge[16:-32]),addr)
            self.assertEqual(relay.routes[user[:8]]['addr'],addr)
        wire.reset_mock()
        relay.datagram_received(packet(b,3,bytes([0,9])),('127.0.0.1',2))
        raw,dst = wire.sendto.call_args.args
        self.assertEqual(dst,('127.0.0.1',1))
        self.assertEqual(raw[16:-32],bytes([0,9]))
        self.assertEqual(raw[-32:],hmac.digest(a[8:],b'D'+raw[:-32],'sha256'))
        relay.datagram_received(packet(b,3,bytes([0,9])),('127.0.0.1',3))
        relay.datagram_received(packet(b,4,bytes([0,10]))[:-32]+bytes(32),('127.0.0.1',3))
        relay.datagram_received(packet(b,3,bytes(1201)),('127.0.0.1',3))
        relay.routes[a[:8]]['active'] -= 6
        relay.datagram_received(packet(b,4,bytes([0,11])),('127.0.0.1',2))
        relay.routes.clear()
        relay.datagram_received(packet(b,5,b'ee'),('127.0.0.1',2))
        wire.sendto.assert_called_once()


class TestPush(unittest.IsolatedAsyncioTestCase):
    async def test_push_payload_offline(self):
        self.room=Room({'devices':{}})
        self.room.tokens['a2']='0'*64
        self.room.push={'sandbox':True,'bundle':'com.example.aurum',
                        'certificate':None,'key':None}
        with patch.object(ssl.SSLContext,'load_cert_chain'), patch('httpx.AsyncClient.post',new_callable=AsyncMock) as post:
            post.return_value.status_code=200
            await self.room.wake('a2','synthetic')
            request=post.await_args
            self.assertEqual(request.args[0],'https://api.sandbox.push.apple.com/3/device/'+'0'*64)
            self.assertEqual(request.kwargs['headers']['apns-topic'],'com.example.aurum.voip')
            self.assertEqual(request.kwargs['headers']['apns-push-type'],'voip')
            self.assertEqual(request.kwargs['headers']['apns-expiration'],'0')
            self.assertEqual(set(request.kwargs['json']),{'aps','call','expires'})

            post.return_value.status_code=410
            await self.room.wake('a2','synthetic')
            self.assertNotIn('a2',self.room.tokens)
            await self.room.handle('a2','token '+'1'*80)
            async def rotate(*args, **kwargs):
                await self.room.handle('a2','token '+'2'*80)
                return post.return_value
            post.side_effect=rotate
            await self.room.wake('a2','synthetic')
            self.assertEqual(self.room.tokens['a2'],'2'*80)


class TestRoom(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        key,cert = (Path(tmp.name)/name for name in ('test.key','test.crt'))
        subprocess.run(['openssl','req','-x509','-newkey','rsa:2048','-nodes','-days','1',
                        '-subj','/CN=localhost','-addext','subjectAltName=IP:127.0.0.1',
                        '-keyout',key,'-out',cert],check=True,capture_output=True)
        server=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        server.load_cert_chain(cert,key)
        self.key,self.cert=key,cert
        self.client=ssl.create_default_context(cafile=cert)
        self.devices={name:{'token':secrets.token_urlsafe(32),'side':name[0]} for name in ('a1','a2','b1')}
        self.room=Room({'devices':self.devices})
        service=await self.enterAsyncContext(serve(self.room.client,'127.0.0.1',0,ssl=server,origins=[None]))
        self.url='wss://127.0.0.1:%s'%service.sockets[0].getsockname()[1]

    async def link(self,name):
        ws=await self.enterAsyncContext(connect(self.url,ssl=self.client,proxy=None))
        await ws.send(self.devices[name]['token'] if name else 'invalid')
        self.assertEqual(await asyncio.wait_for(ws.recv(),3),'online')
        return ws

    async def test_regional_leases(self):
        from server import DatagramRelay, edge_control
        self.room.turn = dict(host='rtc.test',secret=secrets.token_hex(32))
        nodes = {host:secrets.token_urlsafe(32) for host in ('east.test','west.test')}
        self.room.nodes = nodes
        relays = []
        tasks = []
        for token in nodes.values():
            ws = await self.enterAsyncContext(connect(self.url,ssl=self.client,proxy=None))
            relay = DatagramRelay()
            relays.append(relay)
            tasks.append(asyncio.create_task(edge_control(ws,token,relay)))
        async def wait_for(predicate):
            for _ in range(100):
                if predicate():
                    return
                await asyncio.sleep(.02)
            self.fail('Edge state did not converge')
        try:
            await wait_for(lambda:len(self.room.edges)==2)
            a,b,_,call = await self.make_call()
            for peer in (a,b):
                await peer.send('rtc '+call)
            offers = [json.loads((await asyncio.wait_for(peer.recv(),3))[4:]) for peer in (a,b)]
            await wait_for(lambda:all(len(r.routes)==2 for r in relays))
            tags=set()
            for offer in offers:
                self.assertEqual({e['host'] for e in offer['edges']},set(nodes))
                for edge in offer['edges']:
                    raw=base64.b64decode(edge['ticket'])
                    relay=relays[list(nodes).index(edge['host'])]
                    self.assertEqual(relay.routes[raw[:8]]['key'],raw[8:])
                    tags.add(raw[:8])
            self.assertEqual(len(tags),4)
            tasks[0].cancel()
            await asyncio.gather(tasks[0],return_exceptions=True)
            self.assertFalse(relays[0].routes)
            self.assertEqual(len(relays[1].routes),2)
            await a.send('end')
            await wait_for(lambda:not relays[1].routes)
        finally:
            for task in tasks: task.cancel()
            await asyncio.gather(*tasks,return_exceptions=True)

    async def test_invalid_edge(self):
        self.room.nodes = {'edge.test':secrets.token_urlsafe(32)}
        ws = await self.enterAsyncContext(connect(self.url,ssl=self.client,proxy=None))
        await ws.send('edge invalid')
        with self.assertRaises(ConnectionClosed):
            await ws.recv()
        self.assertFalse(self.room.edges)

    async def test_auth(self):
        with self.assertRaises(ConnectionClosed):
            await self.link(None)
        first=await self.link('a1')
        with self.assertRaises(ConnectionClosed):
            await self.link('a1')
        self.assertTrue(first)

    async def make_call(self):
        a,b,c=await self.link('a1'),await self.link('b1'),await self.link('a2')
        await a.send('dial')
        call=(await a.recv()).split()[1]
        self.assertEqual(await b.recv(),'ring '+call)
        await b.send('accept '+call)
        for peer in (a,b):
            self.assertEqual(await peer.recv(),'prepare '+call)
            await peer.send('ready '+call)
        for peer in (a,b):
            self.assertEqual(await peer.recv(),'commit '+call)
        return a,b,c,call

    async def test_slow_receiver_does_not_block_reverse_media(self):
        a,b,c,call=await self.make_call()
        frame=b'\x02'+call.encode()+b'media'
        started,release=asyncio.Event(),asyncio.Event()
        async def slow(message):
            started.set()
            await release.wait()
        with patch.object(self.room.sockets['b1'],'send',slow):
            try:
                await a.send(frame)
                await asyncio.wait_for(started.wait(),1)
                await b.send(frame)
                self.assertEqual(await asyncio.wait_for(a.recv(),1),frame)
            finally:
                release.set()

    async def test_turn_for_live_endpoints_only(self):
        self.room.turn = dict(host='rtc.test',secret=secrets.token_hex(32))
        a,b,c,call = await self.make_call()
        await c.send('rtc '+call)
        await a.send('rtc '+call)
        await a.send('rtc '+call)
        await b.send('rtc '+call)
        offers = [json.loads((await asyncio.wait_for(ws.recv(),3)).removeprefix('ice ')) for ws in (a,b)]
        self.assertEqual([v['offer'] for v in offers],[True,False])
        self.assertNotEqual(offers[0]['user'],offers[1]['user'])
        for config in offers:
            self.assertEqual(config['id'],call)
            self.assertLessEqual(int(config['user'].split(':')[0])-time.time(),14400)
            self.assertNotIn(self.room.turn['secret'],str(config))
        with self.assertRaises(TimeoutError):
            await asyncio.wait_for(c.recv(),0.1)

    async def test_rollback(self):
        a,b,c,old=await self.make_call()
        await a.send('move')
        new=(await a.recv()).split()[1]
        self.assertEqual(await c.recv(),'transfer '+new)
        await c.send('accept '+new)
        self.assertEqual(await b.recv(),'prepare '+new)
        await c.send('ready '+new)
        frame=b'\x02'+old.encode()+secrets.token_bytes(256)
        await c.send(frame)
        await a.send(frame)
        self.assertEqual(await b.recv(),frame)
        await c.close()
        self.assertEqual(await a.recv(),'abort '+new)
        self.assertEqual(await b.recv(),'abort '+new)
        await b.send(frame)
        self.assertEqual(await a.recv(),frame)
        self.assertEqual(self.room.live[0],old)

    async def test_handoff(self):
        a,b,c,old=await self.make_call()
        await a.send('move')
        new=(await a.recv()).split()[1]
        self.assertEqual(await c.recv(),'transfer '+new)
        await c.send('accept '+new)
        for peer in (c,b):
            self.assertEqual(await peer.recv(),'prepare '+new)
            await peer.send('ready '+new)
        self.assertEqual(await a.recv(),'moved '+old)
        for peer in (c,b):
            self.assertEqual(await peer.recv(),'commit '+new)
        await a.send(b'\x02'+old.encode()+b'stale')
        await b.send('end')
        self.assertEqual(await c.recv(),'end '+new)


if __name__ == '__main__':
    unittest.main()
