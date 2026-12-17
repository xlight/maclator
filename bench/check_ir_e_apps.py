import os,subprocess,glob,sys
root=os.getcwd(); bin=os.path.join(root,'target/release/maclator')
c=sorted(glob.glob(os.path.expanduser('~/maclator-sysroot/*/'))); sysroot=c[0].rstrip('/') if c else ''
checks=[('bench/apps/cli/bin/rg',['--version'],'ripgrep'),('bench/apps/cli/bin/fd',['--version'],'fd'),('bench/apps/cli/bin/jq',['--version'],'jq'),('bench/apps/chromium/Chromium.app/Contents/MacOS/Chromium',['--version'],'Chromium'),('bench/apps/codex-arm64/ChatGPT.app/Contents/MacOS/ChatGPT',['--version'],'26.')]
base=dict(os.environ); base['MACLATOR_JIT_IR']='1'; base['MACLATOR_JIT_IR_E']='1'
def run_pass(label, extra):
    env=dict(base); env.update(extra)
    for path,args,needle in checks:
        p=subprocess.run([bin,'--no-aot','--sysroot',sysroot,os.path.join(root,path)]+args,env=env,capture_output=True,text=True,timeout=300)
        out=(p.stdout+p.stderr).strip(); ok=p.returncode==0 and needle in out
        print(('OK' if ok else 'FAIL'),label,path,out.splitlines()[0][:44] if out else '')
        if not ok: sys.exit(1)
    for lab,path in [('vscode','bench/apps/vscode/Visual Studio Code.app/Contents/MacOS/Code'),('dsh','bench/apps/dsh/arm64/DeepSeek Harness.app/Contents/MacOS/DeepSeek Harness')]:
        e=dict(env); e['ELECTRON_RUN_AS_NODE']='1'
        p=subprocess.run([bin,'--no-aot','--sysroot',sysroot,os.path.join(root,path),'-e','console.log(1)'],env=e,capture_output=True,text=True,timeout=300)
        ok=p.returncode==0 and '1' in p.stdout
        print(('OK' if ok else 'FAIL'),label,lab,p.stdout[:20],p.stderr[:60])
        if not ok: sys.exit(1)
for sem in ('0','1'):
    run_pass('sem='+sem, {'MACLATOR_JIT_IR_SEM':sem})
run_pass('fallback=1', {'MACLATOR_JIT_IR_FALLBACK':'1','MACLATOR_JIT_IR_SEM':'0'})
run_pass('loopcache=1', {'MACLATOR_JIT_IR_LOOPCACHE':'1','MACLATOR_JIT_IR_SEM':'1'})
print('PASS: IR_E + IR_SEM A/B + per-insn fallback + loopcache on 7 apps')
