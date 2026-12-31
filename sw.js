const CACHE='equia-v6';
self.addEventListener('install',e=>{self.skipWaiting()});
self.addEventListener('activate',e=>{e.waitUntil(caches.keys().then(ks=>Promise.all(ks.filter(k=>k!==CACHE).map(k=>caches.delete(k)))).then(()=>self.clients.claim()))});
self.addEventListener('fetch',e=>{if(e.request.method!=='GET')return;e.respondWith(fetch(e.request).catch(()=>caches.match(e.request)))});
self.addEventListener('push',e=>{
  let d={};
  try{d=e.data?e.data.json():{}}catch{try{d={body:e.data?e.data.text():''}}catch{}}
  const vista=d.vista||'inicio';
  e.waitUntil(self.registration.showNotification(d.title||'EquIA',{
    body:d.body||'Tienes un aviso de tu equipo.',
    icon:'icono-192.png?v=1',badge:'icono-64.png?v=1',
    tag:d.tag||'equia',data:{url:d.url||('./?vista='+vista),vista}}));
});
self.addEventListener('notificationclick',e=>{
  e.notification.close();
  const vista=e.notification.data?.vista||'inicio';
  const url=e.notification.data?.url||('./?vista='+vista);
  e.waitUntil(clients.matchAll({type:'window',includeUncontrolled:true}).then(async lista=>{
    for(const c of lista){
      if('focus'in c){await c.focus();c.postMessage({vista});return}
    }
    if(clients.openWindow)return clients.openWindow(url);
  }));
});
