export const roomKeyPattern=/^[A-Za-z0-9_-]{20,64}$/;
export const json=(body,status=200)=>Response.json(body,{status,headers:{'Cache-Control':'no-store'}});
export const error=(status,detail)=>json({detail},status);
export function route(method,path){
 if(method==='POST'&&path==='/api/channels')return {kind:'create'};
 const m=path.match(/^\/(api|ws)\/channels\/([A-Za-z0-9_-]{20,64})(\/.*)?$/);if(!m)return null;
 const [,prefix,key,suffix='']=m;
 if(prefix==='ws')return method==='GET'&&!suffix?{kind:'socket',key}:null;
 if(method==='GET'&&!suffix)return {kind:'snapshot',key};
 if(method==='GET'&&suffix==='/usage')return {kind:'usage',key};
 if(['GET','POST'].includes(method)&&suffix==='/archive')return {kind:'archive',key};
 if(method==='POST'&&(['/status','/segments'].includes(suffix)||/^\/segments\/[1-9][0-9]*\/revisions$/.test(suffix)))return {kind:'mutation',key};
 return null;
}
export const ownerMatches=(room,claims)=>room.owner_id===claims.sub&&room.organization_id===claims.oid;
export function usagePayload(room){return {schema_version:1,event_id:`sermo:${room.channel_key}:1:final`,channel_key:room.channel_key,organization_id:room.organization_id,owner_id:room.owner_id,generation:1,started_at:room.started_at,ended_at:room.ended_at,outcome:room.status,completeness:room.status==='closed'?'final':'partial',checkpoint_at:room.checkpoint_at??null,usage:room.usage??null,transcription_model:room.transcription_model,translation_model:room.translation_model};}
