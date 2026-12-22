"""Drive authenticated relay sessions with in-memory WebSocket stand-ins."""
import asyncio
import unittest
import uuid
from server import Room


class Socket:
    def __init__(self, login, *messages, code=1006):
        self.login, self.messages, self.close_code = login, messages, code
        self.sent = []

    async def close(self):
        self.closed = True

    async def recv(self):
        return self.login

    async def send(self, data):
        self.sent.append(data)

    async def __aiter__(self):
        for message in self.messages:
            yield message


class ResumeTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.room = Room({'devices': {n: dict(token=n*32, side=n) for n in 'abc'}})
        self.call = str(uuid.uuid4())
        self.room.live = (self.call, 'a', 'b')
        self.peer = self.room.sockets['b'] = Socket('b'*32)
        self.login = 'resume '+self.call+' '+'a'*32

    async def drop(self):
        ws = Socket('a'*32, 'hold '+self.call)
        await self.room.client(ws)
        self.assertEqual(ws.sent, ['online','resumable '+self.call])
        return self.room.absent['a']

    async def test_resume_routes_media_and_rejects_stale_timer(self):
        marker = await self.drop()
        for login in [self.login[:-32]+'c'*32, self.login.replace(self.call,str(uuid.uuid4())),
                      self.login[:-32]+'x'*32]:
            ws = Socket(login)
            await self.room.client(ws)
            self.assertEqual(ws.sent, [])
            self.assertIs(self.room.absent['a'], marker)
        frame = b'\x02'+self.call.encode()+b'record'
        ws = Socket(self.login, frame)
        await self.room.client(ws)
        self.assertEqual(ws.sent, ['resumed '+self.call])
        self.assertEqual(self.peer.sent, [frame])
        await self.room.expire_resume('a',marker,0)
        self.assertIsNotNone(self.room.live)
        await self.room.expire_resume('a',self.room.absent['a'],0)
        self.assertIsNone(self.room.live)
        self.assertEqual(self.peer.sent[-1], 'end '+self.call)

    async def test_half_open_socket_cannot_end_replacement(self):
        held = asyncio.Event()
        release = asyncio.Event()

        class Stranded(Socket):
            async def __aiter__(self):
                yield 'hold '+call
                held.set()
                await release.wait()
                yield 'end'

        call = self.call
        old = Stranded('a'*32)
        task = asyncio.create_task(self.room.client(old))
        await asyncio.wait_for(held.wait(), 1)
        new = Socket(self.login)
        await self.room.client(new)
        release.set()
        await task
        self.assertTrue(old.closed)
        self.assertEqual(new.sent, ['resumed '+call])
        self.assertIsNotNone(self.room.live)

    async def test_peer_end_prevents_resume(self):
        await self.drop()
        await self.room.handle('b','end')
        ws = Socket(self.login)
        await self.room.client(ws)
        self.assertFalse(ws.sent)
        self.assertFalse(self.room.absent)

    async def test_normal_close_does_not_hold(self):
        await self.room.client(Socket('a'*32, 'hold '+self.call, code=1000))
        self.assertIsNone(self.room.live)
