export function validImage(bytes:Uint8Array,mime:string){
 if(bytes.length<16||bytes.length>768000)return false;
 if(mime==="image/jpeg")return bytes[0]===255&&bytes[1]===216&&bytes[2]===255&&bytes[bytes.length-2]===255&&bytes[bytes.length-1]===217;
 if(mime==="image/png")return [137,80,78,71,13,10,26,10].every((n,i)=>bytes[i]===n);
 if(mime==="image/webp")return String.fromCharCode(...bytes.slice(0,4))==="RIFF"&&String.fromCharCode(...bytes.slice(8,12))==="WEBP";
 return false;
}