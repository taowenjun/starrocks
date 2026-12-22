import json, os, urllib.request, urllib.error, shutil
from pathlib import Path
ACCEPT=', '.join(['application/vnd.oci.image.index.v1+json','application/vnd.docker.distribution.manifest.list.v2+json','application/vnd.oci.image.manifest.v1+json','application/vnd.docker.distribution.manifest.v2+json'])
report=[]
def get(url,headers=None):
 req=urllib.request.Request(url,headers=headers or {})
 with urllib.request.urlopen(req,timeout=45) as r:return json.load(r),r.headers
candidates=[('ghcr.io','starrocks/starrocks/dev-env-ubuntu','main'),('docker.io','starrocks/dev-env-ubuntu','latest'),('docker.io','starrocks/dev-env-ubuntu','main')]
for reg,name,tag in candidates:
 item={'image':reg+'/'+name+':'+tag}
 try:
  if reg=='ghcr.io':
   tok,_=get('https://ghcr.io/token?service=ghcr.io&scope=repository:'+name+':pull')
   endpoint='https://ghcr.io/v2/'+name+'/manifests/'
  else:
   tok,_=get('https://auth.docker.io/token?service=registry.docker.io&scope=repository:'+name+':pull')
   endpoint='https://registry-1.docker.io/v2/'+name+'/manifests/'
  headers={'Authorization':'Bearer '+tok['token'],'Accept':ACCEPT}
  m,h=get(endpoint+tag,headers)
  if 'manifests' in m:
   arch=next(x for x in m['manifests'] if x.get('platform',{}).get('architecture')=='amd64' and x.get('platform',{}).get('os')=='linux')
   m,h=get(endpoint+arch['digest'],headers)
  size=sum(x['size'] for x in m['layers'])
  free=shutil.disk_usage('.').free
  item.update(compressed_bytes=size,free_bytes=free,digest=h.get('Docker-Content-Digest'))
  if size*2.5+15*1024**3>free:
   raise RuntimeError('Insufficient disk for conservative image and build estimate')
  digest=h.get('Docker-Content-Digest')
  if not digest or not digest.startswith('sha256:'):raise RuntimeError('Missing immutable digest')
  image=reg+'/'+name+'@'+digest
  item['selected']=image
  report.append(item)
  Path('evidence/image-probe.json').write_text(json.dumps(report,indent=2))
  Path('evidence/image.txt').write_text(image+'\n')
  print('Selected',image,'compressed GiB',round(size/1024**3,2),flush=True)
  break
 except Exception as e:
  item['error']=str(e)
  report.append(item)
  print(item,flush=True)
  Path('evidence/image-probe.json').write_text(json.dumps(report,indent=2))
else:raise SystemExit('No accessible prebuilt dependency image fits this runner')
