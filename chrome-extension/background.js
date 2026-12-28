const host = "local.kiki.downloader";
const menuID = "kiki-download-link";

chrome.runtime.onInstalled.addListener(() => {
  chrome.contextMenus.removeAll(() => {
    chrome.contextMenus.create({
      id: menuID,
      title: "使用 Kiki 下载器下载",
      contexts: ["link"]
    });
  });
});

function showError(message) {
  const url = `${chrome.runtime.getURL("error.html")}#${encodeURIComponent(message)}`;
  chrome.tabs.create({ url });
}

chrome.contextMenus.onClicked.addListener((info) => {
  if (info.menuItemId !== menuID) return;
  let url;
  try {
    url = new URL(info.linkUrl);
  } catch {
    showError("无法读取选中的链接。");
    return;
  }
  if (url.protocol !== "http:" && url.protocol !== "https:") {
    showError("仅支持 HTTP 或 HTTPS 文件链接。");
    return;
  }
  chrome.runtime.sendNativeMessage(host, { url: url.href }, (response) => {
    if (chrome.runtime.lastError) {
      showError(`无法连接下载器：${chrome.runtime.lastError.message}`);
    } else if (!response || !response.ok) {
      showError(response?.error || "下载器没有返回有效结果。");
    }
  });
});
