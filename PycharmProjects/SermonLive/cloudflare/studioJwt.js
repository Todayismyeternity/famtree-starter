const uuid=/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const bytes=s=>Uint8Array.from(atob(s.replace(/-/g,'+').replace(/_/g,'/').padEnd(Math.ceil(s.length/4)*4,'=')),c=>c.charCodeAt(0));
const decode=s=>JSON.parse(new TextDecoder().decode(bytes(s)));
const cache=new Map();
class StudioAuthError extends Error { constructor(code){super(code);this.code=code;} }
const reject=code=>{throw new StudioAuthError(code);};
export const studioAuthReason=error=>error instanceof StudioAuthError?error.code:'unexpected_verification_error';
export async function verifyStudio(request,env){
 const auth=request.headers.get('Authorization')||'';
 if(!auth)reject('missing_authorization');
 if(!auth.startsWith('Bearer ')||auth.length>8200)reject('invalid_authorization');
 const parts=auth.slice(7).trim().split('.');if(parts.length!==3||parts.some(x=>!x||!/^[A-Za-z0-9_-]+$/.test(x)))reject('invalid_jwt_format');
 let h,p;try{h=decode(parts[0]);p=decode(parts[1]);}catch{reject('invalid_jwt_encoding');}
 if(!h||typeof h!=='object'||!p||typeof p!=='object')reject('invalid_jwt_encoding');
 const issuer=env.SERMON_STUDIO_API_URL?.replace(/\/$/,''),installation=env.SERMON_STUDIO_INSTALLATION_KEY,now=Math.floor(Date.now()/1000);
 if(!issuer?.startsWith('https://')||!installation)reject('identity_not_configured');
 if(h.alg!=='RS256')reject('invalid_algorithm');
 if(h.typ!=='studio-external+jwt')reject('invalid_token_header_type');
 if(typeof h.kid!=='string'||!h.kid||h.kid.length>128)reject('invalid_key_id');
 if(p.iss!==issuer)reject('issuer_mismatch');
 if(p.aud!==`urn:integribyte:app-runtime:${installation}`)reject('audience_mismatch');
 if(p.installation_key!==installation)reject('installation_mismatch');
 if(p.token_use!=='studio_external_access')reject('invalid_token_use');
 for(const k of ['sub','oid','sid','jti'])if(typeof p[k]!=='string'||!uuid.test(p[k]))reject(`invalid_${k}_claim`);
 for(const k of ['iat','nbf','exp'])if(!Number.isSafeInteger(p[k]))reject(`invalid_${k}_claim`);
 if(p.exp<=now)reject('token_expired');
 if(p.exp<=p.iat||p.exp-p.iat>300||p.nbf>p.exp)reject('invalid_token_lifetime');
 if(p.nbf>now+30||p.iat>now+30)reject('token_not_yet_valid');
 let e=cache.get(issuer);
 if(!e||((e.expires<=Date.now()||!e.keys.has(h.kid))&&Date.now()-e.fetched>=5000)){
  let res;try{res=await fetch(`${issuer}/api/v1/app-runtime/.well-known/jwks.json`,{redirect:'manual',signal:AbortSignal.timeout(8000)});}catch(e){
   const kind=e?.name==='TimeoutError'?'timeout':e?.name==='AbortError'?'aborted':e?.name==='TypeError'?'type_error':'other';
   console.warn('sermo studio jwks transport failure',kind);reject('jwks_fetch_failed');
  }
  if(!res.ok){const status=res.status;await res.body?.cancel().catch(()=>{});console.warn('sermo studio jwks HTTP status',status);reject(status>=300&&status<400?'jwks_redirect_rejected':'jwks_http_error');}
  const keys=new Map();try{for(const j of (await res.json()).keys){if(j.kty!=='RSA'||j.alg!=='RS256'||j.use!=='sig')continue;if(keys.has(j.kid)||bytes(j.n).length<256)reject('invalid_jwks');keys.set(j.kid,await crypto.subtle.importKey('jwk',j,{name:'RSASSA-PKCS1-v1_5',hash:'SHA-256'},false,['verify']));}}catch{reject('invalid_jwks');}
  e={keys,fetched:Date.now(),expires:Date.now()+300000};cache.set(issuer,e);
 }
 const key=e?.expires>Date.now()&&e.keys.get(h.kid);if(!key)reject('signing_key_unavailable');
 let valid;try{valid=await crypto.subtle.verify('RSASSA-PKCS1-v1_5',key,bytes(parts[2]),new TextEncoder().encode(`${parts[0]}.${parts[1]}`));}catch{reject('signature_verification_failed');}
 if(!valid)reject('invalid_signature');
 return {...p,sub:p.sub.toLowerCase(),oid:p.oid.toLowerCase()};
}
