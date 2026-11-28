import { useEffect, useState } from 'react';
import { api } from '../api/tauri';
import { formatBytes } from '../utils/format';
import type { LanSnapshot } from '../types/ipc';

export function ShareView({lan, onError}:{lan:LanSnapshot|null; onError:(e:unknown)=>void}) {
  const [paths,setPaths]=useState<string[]>([]);
  useEffect(()=>{ let disposed=false; void api.lanSetBrowsing(true).catch(e=>{if(!disposed) onError(e)}); return()=>{disposed=true; void api.lanSetBrowsing(false).catch(()=>{})} },[]);
  const run=(action:()=>Promise<unknown>)=>{void action().catch(onError)};
  return <main className="page"><section className="bento-card panel"><h2>Share</h2>
    <label><input type="checkbox" checked={lan?.receivingEnabled??false} onChange={e=>run(()=>api.lanSetReceiving(e.target.checked))}/> Visible on local network</label>
    <div className="toolbar"><button onClick={()=>run(async()=>{const files=await api.lanPickFiles(); setPaths(p=>[...new Set([...p,...files])])})}>Add files</button><button onClick={()=>run(async()=>{const path=await api.lanPickFolder(); if(path)setPaths(p=>[...new Set([...p,path])])})}>Add folder</button></div>
    {paths.map(path=><div className="settings-row" key={path}><span className="path">{path}</span> <button onClick={()=>setPaths(p=>p.filter(x=>x!==path))}>Remove</button></div>)}
    <h3>Nearby devices</h3>{lan?.discoveryError&&<p className="error-text">{lan.discoveryError}</p>}{!lan?.peers.length&&<p>No nearby devices found</p>}{lan?.peers.map(peer=><div className="settings-row toolbar" key={peer.id}><strong>{peer.name}</strong><span className="badge">{peer.os==='macos'?'macOS':'Windows'}</span><button disabled={!paths.length} onClick={()=>run(()=>api.lanSendPaths(peer.id,paths))}>Send</button></div>)}
    <h3>Transfers</h3>{lan?.transfers.slice().reverse().map(t=><div className="settings-row" key={t.id}><div className="toolbar"><strong>{t.direction==='outgoing'?'To':'From'} {lan.peers.find(p=>p.id===t.peerId)?.name??t.peerId}</strong><span>{t.status}</span>{!['completed','failed','cancelled'].includes(t.status)&&<button onClick={()=>run(()=>api.lanCancelTransfer(t.id))}>Cancel</button>}</div><progress className="lan-progress" max={t.totalBytes||1} value={t.bytesTransferred}/><small>{formatBytes(t.bytesTransferred)} / {formatBytes(t.totalBytes)} {t.error&&` · ${t.error}`}</small></div>)}
  </section></main>
}
