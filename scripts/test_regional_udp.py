"""Two separate loopback UDP listeners with real WSS leases and packet I/O."""
import asyncio
import base64
import hmac
from pathlib import Path
import secrets
import socket
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "services/calls"))
import test_service as suite
from server import DatagramRelay, edge_control
from websockets.asyncio.client import connect


class TwoNodes(unittest.IsolatedAsyncioTestCase):
    asyncSetUp = suite.TestRoom.asyncSetUp
    link = suite.TestRoom.link
    make_call = suite.TestRoom.make_call

    async def test_independent_listeners(self):
        loop = asyncio.get_running_loop()
        self.room.turn = dict(host="home.test", secret=secrets.token_hex(32))
        self.room.nodes = {name: secrets.token_urlsafe(32) for name in ("a.test","b.test")}
        tasks, nodes = [], {}
        try:
            for host, token in self.room.nodes.items():
                ws = await self.enterAsyncContext(connect(self.url, ssl=self.client, proxy=None))
                transport, relay = await loop.create_datagram_endpoint(
                    DatagramRelay, local_addr=("127.0.0.1",0))
                self.addCleanup(transport.close)
                nodes[host] = transport.get_extra_info("sockname"), relay
                tasks.append(asyncio.create_task(edge_control(ws,token,relay)))
            async with asyncio.timeout(4):
                while len(self.room.edges) != 2:
                    await asyncio.sleep(.01)
                a,b,_,call = await self.make_call()
                for peer in (a,b):
                    await peer.send("rtc "+call)
                grants = []
                for peer in (a,b):
                    offer = suite.json.loads((await peer.recv())[4:])
                    grants.append({e["host"]:base64.b64decode(e["ticket"]) for e in offer["edges"]})
                while any(len(node.routes)!=2 for _,node in nodes.values()):
                    await asyncio.sleep(.01)
                for index,(host,(addr,node)) in enumerate(nodes.items()):
                    await self.roundtrip(addr,node,[grant[host] for grant in grants])
                    tasks[index].cancel()
                    await asyncio.gather(tasks[index],return_exceptions=True)
                    self.assertFalse(node.routes)
                await a.send("end")
        finally:
            for task in tasks:
                task.cancel()
            await asyncio.gather(*tasks,return_exceptions=True)

    async def roundtrip(self,addr,node,keys):
        loop = asyncio.get_running_loop()
        sockets = []
        def send(i,n,data):
            key = keys[i]
            body = key[:8]+n.to_bytes(8,"big")+data
            sockets[i].send(body+hmac.digest(key[8:],b"U"+body,"sha256"))
        async def receive(i):
            packet = await loop.sock_recv(sockets[i],1200)
            self.assertEqual(packet[:8],keys[i][:8])
            self.assertEqual(packet[-32:],hmac.digest(keys[i][8:],b"D"+packet[:-32],"sha256"))
            return packet[16:-32]
        for i in range(2):
            sock = socket.socket(socket.AF_INET,socket.SOCK_DGRAM)
            self.addCleanup(sock.close)
            sock.setblocking(False)
            sock.connect(addr)
            sockets.append(sock)
            send(i,1,bytes([0,1]))
            challenge = await receive(i)
            self.assertEqual(challenge[0],3)
            send(i,2,challenge)
        while not all(route["addr"] for route in node.routes.values()):
            await asyncio.sleep(.01)
        for i in range(2):
            payload = bytes([2])+secrets.token_bytes(1000)
            send(i,3,payload)
            self.assertEqual(await receive(1-i),payload)


if __name__ == "__main__":
    unittest.main()
