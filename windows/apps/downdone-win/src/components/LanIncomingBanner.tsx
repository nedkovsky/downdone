import { api } from '../api/tauri';
import { formatBytes } from '../utils/format';
import type { LanIncomingRequestInfo } from '../types/ipc';
export function LanIncomingBanner({request,onError}:{request:LanIncomingRequestInfo;onError:(e:unknown)=>void}) { const o=request.offer; return <div className="global-toast" role="dialog" aria-label="Incoming share"><div><strong>{o.senderName}</strong> <span className="badge">{o.os==='macos'?'macOS':'Windows'}</span><p>{o.shareName} · {o.fileCount} files · {formatBytes(o.totalBytes)}</p><div className="toolbar"><button onClick={()=>void api.lanAcceptIncoming(request.id).catch(onError)}>Accept</button><button onClick={()=>void api.lanDeclineIncoming(request.id).catch(onError)}>Decline</button></div></div></div> }
