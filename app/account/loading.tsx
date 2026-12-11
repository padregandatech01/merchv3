export default function Loading() {
  return (
    <main className="account-frame" aria-busy="true" aria-label="Loading account">
      <div className="account-header" aria-hidden="true">
        <div className="min-w-0 flex-1 space-y-2">
          <div className="skeleton h-4 w-32" />
          <div className="skeleton h-6 w-48 max-w-full" />
          <div className="skeleton h-4 w-28" />
        </div>
        <div className="skeleton h-10 w-24 shrink-0" />
      </div>
    </main>
  );
}
