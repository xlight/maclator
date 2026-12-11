#!/usr/bin/env python3
"""Lock IR_SEM semantic lowering to the direct emitter on synthetic forms."""
import os,subprocess,sys
ROOT=os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BIN=os.environ.get('MACLATOR_BIN',os.path.join(ROOT,'target','release','maclator'))
WORDS=['d2800000','d2c0002a','52800063','52c00063','92800000','12800003','91000420','d1000420','91000441','d1000441','92401c20','b2401c20','d2401c20','f2401c20','b2400000','f9400020','b9400020','f9000020','b9000020','f9400420','8b021420','cb021420','8b022080','cb022080','8b021a20','9b020c20','9b028c20','9b024c20','9b427820','9bc27820','9b427c20','9ac22020','9ac22420','9ac22820','9ac22c20','10000000','90000000','10000020','90000020','dac00020','dac00420','dac01020','dac01040','dac01060','9ac20820','9ac20c20','9ac20840','9ac20c40','9a820020','9a820420','9a9f0420','9a820820','f8408020','f8008020','b8404020','b8004020','da820020','da820420','f8626820','f8226820','b8626820','b8226820','f8627820','39800020','79800020','b9800020','39c00020','79c00020','11000420','51000420','11000440','51000440','11000020','12001c20','32001c20','52001c20','72001c20','1200fc20','aa0103e0','aa1f03e0','aa0003e0','aa0107e0','2a0103e0','2a1f03e0','2a0003e0','2a0107e0','1ac22020','1ac22420','1ac22820','1ac22c20','1a820020','1a820420','5a820020','5a820420','1ac20820','1ac20c20','5ac00020','5ac00420','5ac01020','5ac01420','1b020c20','1b028c20','9a820820','5a820820','5a820c20','da820820','da820c20','12000c20','1200fc20','9bc27c20','9b427c20','0b020020','0b021420','4b020020','8b020020','5ac00820','dac00c20','5ac00840','dac00c40']
base=dict(os.environ,MACLATOR_JIT_IR='1',MACLATOR_JIT_IR_E='1')
for w in WORDS:
 a=dict(base,MACLATOR_JIT_IR_SEM='0'); b=dict(base,MACLATOR_JIT_IR_SEM='1')
 p=subprocess.run([BIN,'--jit-dump',w],env=a,capture_output=True,text=True,timeout=60)
 q=subprocess.run([BIN,'--jit-dump',w],env=b,capture_output=True,text=True,timeout=60)
 assert p.returncode==q.returncode==0, f'{w}: rc {p.returncode}/{q.returncode}'
 assert p.stdout==q.stdout, f'{w}: SEM changed emitted bytes'
print(f'PASS: IR_SEM byte-identical on {len(WORDS)} synthetic forms')
