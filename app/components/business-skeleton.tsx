export default function BusinessSkeleton({section,role}:{section:string;role:string}){
 const shop=section==="catalog"&&role==="buyer",cards=section==="catalog";
 return <div aria-busy="true" aria-label="Loading records" className="space-y-4"><div aria-hidden="true">
 {shop&&<div className="grid gap-2 sm:grid-cols-2 lg:grid-cols-3 mb-4">{Array.from({length:4},(_,i)=><div key={i} className="space-y-2"><div className="skeleton h-4 w-20"/><div className="skeleton h-12 w-full"/></div>)}</div>}
 <div className={cards?"grid gap-3 sm:grid-cols-2":"space-y-3"}>{Array.from({length:2},(_,i)=><div className="management-card space-y-3" key={i}><div className="skeleton h-5 w-2/3"/><div className="skeleton h-4 w-1/2"/>{shop&&<><div className="skeleton h-6 w-24"/><div className="skeleton h-12 w-full"/></>}{section!=="queue"&&<div className="skeleton h-10 w-32"/>}</div>)}</div>
 </div></div>;
}