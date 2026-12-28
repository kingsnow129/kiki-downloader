const message = location.hash.slice(1);
try {
  document.getElementById("error").textContent = decodeURIComponent(message);
} catch {
  document.getElementById("error").textContent = "无法读取错误信息。";
}
