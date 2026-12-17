import os,subprocess,glob,sys
root=os.getcwd(); b=os.path.join(root,'target/release/maclator')
c=sorted(glob.glob(os.path.expanduser('~/maclator-sysroot/*/'))); s=c[0].rstrip('/') if c else ''
checks=[('bench/apps/cli/bin/rg',['--version'],'ripgrep'),('bench/apps/cli/bin/fd',['--version'],'fd'),('bench/apps/cli/bin/jq',['--version'],'jq'),('bench/apps/chromium/Chromium.app/Contents/MacOS/Chromium',['--version'],'Chromium'),('bench/apps/codex-arm64/ChatGPT.app/Contents/MacOS/ChatGPT',['--version'],'26.')]
e=dict(os.environ,MACLATOR_JIT_IR='1',MACLATOR_JIT_IR_E='1',MACLATOR_JIT_IR_WB='1')
for p,a,n in checks:
 r=subprocess.run([b,'--no-aot','--sysroot',s,os.path.join(root,p)]+a,env=e,capture_output=True,text=True,timeout=300)
 o=r.stdout+r.stderr; ok=r.returncode==0 and n in o; print('OK' if ok else 'FAIL',p,o.splitlines()[0][:44] if o else '')
 if not ok: sys.exit(1)
for l,p in [('vscode','bench/apps/vscode/Visual Studio Code.app/Contents/MacOS/Code'),('dsh','bench/apps/dsh/arm64/DeepSeek Harness.app/Contents/MacOS/DeepSeek Harness')]:
 x=dict(e); x['ELECTRON_RUN_AS_NODE']='1'
 r=subprocess.run([b,'--no-aot','--sysroot',s,os.path.join(root,p),'-e','console.log(1)'],env=x,capture_output=True,text=True,timeout=300)
 ok=r.returncode==0 and '1' in r.stdout; print('OK' if ok else 'FAIL',l,r.stdout[:20],r.stderr[:60])
 if not ok: sys.exit(1)
print('PASS: IR_WB on 7 apps')
