"use client";
export default function AccountError({ reset }: { reset: () => void }) {
  return (
    <main className="login-frame">
      <section className="login-card">
        <h1 className="text-lg font-semibold">Unable to load account</h1>
        <button type="button" onClick={reset} className="primary-button mt-5 w-full">Try again</button>
      </section>
    </main>
  );
}
