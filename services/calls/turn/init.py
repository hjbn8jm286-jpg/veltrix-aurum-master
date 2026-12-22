import ipaddress,os,pathlib,secrets,sys
os.umask(0o077)
inside,outside=map(ipaddress.IPv4Address,sys.argv[1:])
target=pathlib.Path('private.conf')
with target.open('x') as f:
    f.write(pathlib.Path('turnserver.conf').read_text())
    f.write(f'listening-ip={inside}\nrelay-ip={inside}\nexternal-ip={outside}/{inside}\n')
    f.write('static-auth-secret='+secrets.token_hex(32)+'\n')
os.chown(target,65534,65534)
