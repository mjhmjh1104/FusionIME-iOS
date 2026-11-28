#!/usr/bin/env python3
"""Derive a small, read-only touch language model from the original dictionaries.

This does not prune conversion searches or change their ranking. All source
readings contribute to scalar n-grams; only the compact probabilities ship.
"""
from collections import defaultdict
from pathlib import Path
import hashlib, json, math, os, sqlite3, subprocess, tempfile, unicodedata

ROOT=Path(__file__).resolve().parents[1]
RAW=ROOT.parent/'android/app/src/main/res/raw'
CORE=ROOT/'FusionCore/Sources'
OUT=CORE/'FusionCore/Resources/touch-model.sqlite'
START='\x02'
LATIN={'english':'en','german':'de','spanish':'es','french':'fr','italian':'it','portuguese':'pt_br','korean':'ko'}

def normalize(text,mode):
    text=text.lower()
    if mode=='japanese':
        text=''.join(chr(ord(c)-0x60) if 0x30a1<=ord(c)<=0x30f6 else c for c in text)
    if mode=='pinyin': text=text.replace('ü','v')
    return unicodedata.normalize('NFKD',text)

def main():
    inputs=[Path(__file__),ROOT/'Scripts/export_touch_words.cpp',ROOT/'Resources/lexicon.sqlite']
    inputs += [RAW/f'main_{lang}.dict' for lang in LATIN.values()]
    inputs += sorted((CORE/'CLatin').rglob('*.cpp'))+sorted((CORE/'CLatin').rglob('*.h'))
    digest=hashlib.sha256()
    for path in inputs:
        digest.update(str(path.relative_to(ROOT.parent)).encode())
        with path.open('rb') as stream:
            for chunk in iter(lambda:stream.read(1024*1024),b''): digest.update(chunk)
    fingerprint=digest.hexdigest()
    if OUT.exists():
        with sqlite3.connect(f'file:{OUT}?mode=ro',uri=True) as db:
            if db.execute('PRAGMA user_version').fetchone()[0]==1 and db.execute('SELECT value FROM metadata WHERE key="source"').fetchone()==(fingerprint,):
                print('Touch language model is current.');return
    with tempfile.TemporaryDirectory(prefix='fusion-touch-build-') as tmp:
        exporter=Path(tmp)/'export'
        env={**os.environ,'DEVELOPER_DIR':os.environ.get('DEVELOPER_DIR','/Applications/Xcode.app/Contents/Developer')}
        print('Building the original dictionary reader…',flush=True)
        subprocess.run(['xcrun','clang++','-std=c++17','-O2','-w','-I'+str(CORE/'CLatin'),'-I'+str(CORE/'CLatin/Engine'),
                        str(ROOT/'Scripts/export_touch_words.cpp'),*[str(p) for p in sorted((CORE/'CLatin').rglob('*.cpp'))],'-o',str(exporter)],env=env,check=True)
        source=sqlite3.connect(f'file:{ROOT/"Resources/lexicon.sqlite"}?mode=ro',uri=True)
        temp=OUT.with_suffix('.building');temp.unlink(missing_ok=True)
        output=sqlite3.connect(temp)
        output.executescript('PRAGMA journal_mode=OFF; CREATE TABLE grams(mode TEXT,context TEXT,next TEXT,probability REAL NOT NULL,PRIMARY KEY(mode,context,next)) WITHOUT ROWID; CREATE TABLE metadata(key TEXT PRIMARY KEY,value TEXT NOT NULL) WITHOUT ROWID; PRAGMA user_version=1;')
        totals={}
        modes=list(LATIN)+['japanese','pinyin','zhuyin','cangjie','quick','dayi','jyutping','vietnamese','vietnamese-qwerty']
        for mode in modes:
            grams=defaultdict(lambda:defaultdict(float))
            def add(text,weight):
                text=normalize(text,mode)
                if not text or not math.isfinite(weight) or weight<=0: return
                history=START
                for char in text+' ':
                    if char==START or char in '\r\n\t': continue
                    for length in range(min(3,len(history))+1):
                        grams[history[-length:] if length else ''][char]+=weight
                    history=(history+char)[-3:]
            if mode in LATIN:
                words=Path(tmp)/f'{mode}.txt'
                with words.open('w') as stream:
                    subprocess.run([str(exporter),str(RAW/f'main_{LATIN[mode]}.dict')],stdout=stream,check=True)
                for line in words.read_text().splitlines():
                    score,points=line.split('\t');score=int(score)
                    if score>=0: add(''.join(chr(int(p,16)) for p in points.split(',')),math.exp(score/32))
            datasets={'korean':[('korean','reading')],'japanese':[('japanese','reading')],
                      'pinyin':[('pinyin','reading')],'zhuyin':[('zhuyin','reading')],
                      'cangjie':[('cangjie','reading')],'quick':[('quick','reading')],'dayi':[('dayi','reading')],
                      'jyutping':[('jyutping','reading')],
                      'vietnamese':[('vietnamese','text'),('nomTelex','reading')],
                      'vietnamese-qwerty':[('vietnamese','reading'),('nom','reading')]}
            for dataset,column in datasets.get(mode,[]):
                for text,score in source.execute(f'SELECT {column},MAX(score) FROM entries WHERE mode=? GROUP BY {column}',(dataset,)):
                    weight=1+max(0,score) if dataset in ('cangjie','quick','dayi','jyutping') else math.exp(max(-20,min(20,score)))
                    add(text,weight)
            count=0
            for context,values in sorted(grams.items()):
                total=sum(values.values())
                output.executemany('INSERT INTO grams VALUES (?,?,?,?)',[(mode,context,char,weight/total) for char,weight in sorted(values.items())])
                count+=len(values)
            totals[mode]=count
            print(mode,count,flush=True)
        assert all(totals.values()),totals
        output.execute('INSERT INTO metadata VALUES (?,?)',('source',fingerprint))
        output.execute('INSERT INTO metadata VALUES (?,?)',('counts',json.dumps(totals,sort_keys=True)))
        output.commit();output.execute('VACUUM');output.close();source.close();temp.replace(OUT)
        print(f'Touch model: {OUT.stat().st_size:,} bytes',flush=True)

if __name__=='__main__': main()
