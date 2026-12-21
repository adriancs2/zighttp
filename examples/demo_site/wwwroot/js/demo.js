const btn = document.getElementById('btn-echo');
if (btn) {
  btn.addEventListener('click', async () => {
    const input = document.getElementById('json-input');
    const out = document.getElementById('echo-out');
    const res = await fetch('/api/echo', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ message: input.value })
    });
    out.textContent = await res.text();
  });
}
