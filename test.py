"""Integration test: two loopback APIs and real bare Git remotes, no account access."""
import json, os, subprocess, tempfile, threading
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from urllib.parse import urlsplit, parse_qs

hosts = ['github.com','gitlab.com']
names = ['alice','bob']
repos = [{},{}]
releases = {}
files = {}
blobs = {}
writes = []

def git(path,*args):
    return subprocess.check_output(['git','-C',str(path),*args],text=True).strip()

def add(i,n,desc='demo',vis='private'):
    path = Path(hosts[i],n)
    path.mkdir(parents=True)
    git(path,'init','--bare','-q','-b','main')
    r = dict(id=len(repos[i])+1,name=n,path=n,visibility=vis,description=desc,
             owner={'id':1},namespace={'full_path':names[i]},default_branch='main')
    repos[i][n]=r
    releases[i,n]={}
    return r

def commit(i,n,content,tag=None):
    with tempfile.TemporaryDirectory() as work:
        git(work,'clone','-q',str(Path(hosts[i],n).resolve()),'.')
        Path(work,'README.md').write_text(content)
        git(work,'add','README.md')
        git(work,'-c','user.name=Test','-c','user.email=test@example.org','commit','-qm',content)
        if tag:
            git(work,'tag',tag)
            git(work,'branch','feature')
        git(work,'push','-q','origin','--all')
        git(work,'push','-q','origin','--tags')
        return git(work,'rev-parse','HEAD')

class Handler(BaseHTTPRequestHandler):
    def log_message(self,*args): pass
    def reply(self,obj):
        body=obj if isinstance(obj,bytes) else json.dumps(obj).encode()
        self.send_response(200)
        self.send_header('Content-Length',str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def do_GET(self):
        u=urlsplit(self.path)
        i=int(u.path.startswith('/gl/'))
        assert self.headers.get('PRIVATE-TOKEN' if i else 'Authorization')==('lab' if i else 'Bearer hub')
        path=u.path[3:]
        post=self.command!='GET'
        raw=self.rfile.read(int(self.headers.get('Content-Length',0)))
        data=json.loads(raw) if raw and self.headers.get('Content-Type')=='application/json' else {}
        if post: writes.append((self.command,path))
        if path=='/user':return self.reply(dict(id=1,login=names[i],username=names[i]))
        if path in ['/user/repos','/users/1/projects','/projects']:
            if post:return self.reply(add(i,data['name'],data['description'],data.get('visibility','private' if data.get('private') else 'public')))
            return self.reply(list(repos[i].values()))
        parts=path.split('/')
        n=next(n for n,r in repos[i].items() if str(r['id'])==parts[2]) if i else parts[3]
        tail=parts[3 if i else 4:]
        if not tail:
            repos[i][n].update(data)
            return self.reply(repos[i][n])
        if tail[0] in ('packages','uploads'):
            if post:blobs[self.path]=raw
            return self.reply({} if post else blobs[self.path])
        rel=releases[i,n]
        if len(tail)==1:
            if post:
                tag=data['tag_name']
                rel[tag]=dict(data,id=len(rel)+1)
                files[i,n,tag]=[]
                return self.reply(rel[tag])
            return self.reply(list(rel.values()))
        if tail[1]=='assets':return self.reply(blobs[int(tail[2])])
        tag=tail[1] if i else next(t for t,x in rel.items() if str(x['id'])==tail[1])
        if len(tail)==2:
            rel[tag].update(data)
            return self.reply(rel[tag])
        assets=files[i,n,tag]
        if not post:return self.reply(assets)
        aid=len(blobs)+50
        if not i:
            data={'name':parse_qs(u.query)['name'][0]}
            blobs[aid]=raw
        a=dict(data,id=aid)
        assets.append(a)
        return self.reply(a)
    do_POST=do_PATCH=do_PUT=do_GET

def run(*opts,expected=0):
    p=subprocess.run([str(client),*opts],capture_output=True,text=True)
    print(p.stdout,p.stderr)
    assert p.returncode==expected
    return p.stdout+p.stderr

def test():
    add(0,'alice',vis='public')
    add(1,'tool')
    head=commit(0,'alice','hello','v1')
    commit(1,'tool','test')
    releases[0,'alice']['v1']=dict(id=1,tag_name='v1',name='One',body='Notes')
    files[0,'alice','v1']=[dict(id=1,name='plugin.jar')]
    blobs[1]=bytes(range(256))*1000
    run()
    assert not writes
    run('--apply')
    assert git('gitlab.com/bob','rev-parse','feature')==head
    assert git('gitlab.com/bob','rev-parse','refs/tags/v1')==head
    assert repos[0]['tool']['visibility']=='private'
    assert repos[1]['bob']['visibility']=='public'
    assert blobs[urlsplit(files[1,'bob','v1'][0]['url']).path]==blobs[1]
    writes.clear()
    run('--apply')
    assert not writes
    add(0,'new')
    head=commit(1,'bob','new readme')
    repos[1]['bob']['description']='updated'
    releases[1,'bob']['v1']['description']='Changed'
    path='/gl/projects/2/packages/generic/demo/1.0.0/example.zip'
    blobs[path]=b'archive'
    files[1,'bob','v1'].append(dict(id=42,name='example.zip',url=base+path))
    upload='/uploads/'+'a'*32+'/data.bin'
    blobs['/gl/projects/2'+upload]=b'project upload'
    files[1,'bob','v1'].append(dict(id=43,name='data.bin',url='https://gitlab.com/-/project/2'+upload))
    run('--apply')
    copies={a['name']:blobs[a['id']] for a in files[0,'alice','v1']}
    assert copies['data.bin']==b'project upload'
    assert copies['example.zip']==b'archive'
    assert releases[0,'alice']['v1']['body']=='Changed'
    assert git('github.com/alice','rev-parse','HEAD')==head
    assert repos[0]['alice']['description']=='updated' and 'new' in repos[1]
    git('github.com/alice','tag','clash','HEAD')
    commit(0,'alice','left')
    commit(1,'bob','right')
    git('gitlab.com/bob','tag','clash','HEAD')
    blobs[path]=b'conflicting bytes'
    repos[0]['alice']['description']='left'
    repos[1]['bob']['description']='right'
    repos[0]['tool']['visibility']='public'
    writes.clear()
    result=run('--apply',expected=1)
    assert 'tag conflict tags/clash' in result and 'SHA-256 mismatch' in result
    assert 'diverged heads/main' in result and 'visibility mismatch' in result and 'different values' in result
    assert not writes
    del repos[1]['new']
    assert 'missing or replaced' in run('--only','new','--apply',expected=1)
    assert not writes

source = Path(__file__).with_name('gitsync.sh').read_text()
with tempfile.TemporaryDirectory() as tmp:
    os.chdir(tmp)
    os.environ.update(GITHUB_TOKEN='hub',GITLAB_TOKEN='lab',GIT_CONFIG_GLOBAL=os.devnull,GIT_CONFIG_NOSYSTEM='1')
    with HTTPServer(('127.0.0.1',0),Handler) as server:
        os.environ['MOCK_PORT']=str(server.server_port)
        base='http://127.0.0.1:'+str(server.server_port)
        threading.Thread(target=server.serve_forever,daemon=True).start()
        # Only the temporary copy can reach the mock endpoints.
        client = Path(tmp, 'test-client')
        source = source.replace('https://api.github.com',base+'/gh').replace('https://gitlab.com/api/v4',base+'/gl').replace('https://uploads.github.com',base+'/gh')
        start=source.index('remote() {')
        source=source[:start]+'''remote() { echo "$PWD/${host[$1]}/${slug[$1]}"; }'''+source[source.index('\n',start):]
        client.write_text(source)
        client.chmod(0o700)
        test()
        server.shutdown()
