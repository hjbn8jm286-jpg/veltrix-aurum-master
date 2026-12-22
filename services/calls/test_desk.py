import asyncio
import secrets
import unittest
from websockets.asyncio.client import connect
from websockets.asyncio.server import serve
from websockets.exceptions import ConnectionClosed
from server import Room

class DeskTest(unittest.IsolatedAsyncioTestCase):
    async def test_scoped(self):
        users={n:dict(side=n[0],token=secrets.token_hex(20)) for n in ['a1','b1','b2']}
        r=Room(dict(devices=users))
        code=secrets.token_hex(32)
        async with serve(r.client,'127.0.0.1',0,compression=None) as server:
            url='ws://127.0.0.1:'+str(server.sockets[0].getsockname()[1])
            async def join(token):
                socket=await connect(url)
                await socket.send('desk1 '+code+' '+token)
                return socket
            a=await join(users['a1']['token'])
            self.assertEqual(await a.recv(),'waiting')
            for token in ['bad',users['a1']['token']]:
                with self.assertRaises(ConnectionClosed):
                    await (await join(token)).recv()
            b=await join(users['b1']['token'])
            for peer in [a,b]:
                self.assertEqual(await peer.recv(),'ready')
            with self.assertRaises(ConnectionClosed):
                await (await join(users['b2']['token'])).recv()
            for x,y in [(a,b),(b,a)]:
                frame=secrets.token_bytes(120000)
                await x.send(frame)
                self.assertEqual(await y.recv(),frame)
            self.assertFalse(r.sockets)
            await a.close()
            await asyncio.wait_for(b.wait_closed(),3)
        self.assertFalse(r.desk_rooms or r.desk_devices)

if __name__ == '__main__':
    unittest.main()
