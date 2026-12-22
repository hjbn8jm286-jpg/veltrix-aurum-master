"""Shape both directions of the native CallSoak executable over UDP loopback."""
import asyncio
import random
import sys


RECOVERY = '--recovery' in sys.argv


class Link(asyncio.DatagramProtocol):
    def __init__(self, seed):
        self.start = None
        self.dest = None
        self.received = self.dropped = self.forwarded = 0
        self.rng = random.Random(seed)

    def connection_made(self, transport):
        self.transport = transport
        self.port = transport.get_extra_info('sockname')[1]

    def datagram_received(self, data, _):
        now = asyncio.get_running_loop().time()
        if self.start is None:
            self.start = now
        if RECOVERY and now - self.start >= 9:
            if now - self.start >= 14:
                self.transport.sendto(data, ('127.0.0.1', self.dest))
            return
        self.received += 1
        if (self.received - 1) % 10 == 0:
            self.drop = self.rng.randrange(10)
        if (self.received - 1) % 10 == self.drop:
            self.dropped += 1
            return
        loop = asyncio.get_running_loop()
        loop.call_later(0.300, self.send, data, loop.time())

    def send(self, data, start):
        if asyncio.get_running_loop().time() - start < 0.299:
            return
        self.transport.sendto(data, ('127.0.0.1', self.dest))
        self.forwarded += 1


async def main():
    loop = asyncio.get_running_loop()
    links = [Link(93), Link(94)]
    for link in links:
        await loop.create_datagram_endpoint(lambda: link, local_addr=('127.0.0.1', 0))
    proc = await asyncio.create_subprocess_exec(sys.argv[1], '60', *(str(x.port) for x in links),
                                                stdout=asyncio.subprocess.PIPE)
    try:
        _, left, right = (await proc.stdout.readline()).split()
        links[0].dest, links[1].dest = int(right), int(left)
        print((await asyncio.wait_for(proc.stdout.read(), 85)).decode())
        assert await proc.wait() == 0
        if RECOVERY:
            print('PASS 5s outage then automatic 1080p recovery')
            return
        for link in links:
            print('300ms one way', link.received, 'dropped', link.dropped, 'forwarded', link.forwarded)
            assert link.received > 3000 and abs(link.dropped / link.received - 0.1) < 0.001
            assert link.forwarded + link.dropped == link.received
    finally:
        if proc.returncode is None:
            proc.kill()
            await proc.wait()
        for link in links:
            link.transport.close()


if __name__ == '__main__':
    asyncio.run(main())
