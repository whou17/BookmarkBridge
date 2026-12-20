import type { PopupStatusResponse } from "./protocol.js";

const dot = document.getElementById("statusDot") as HTMLSpanElement;
const statusText = document.getElementById("statusText") as HTMLDivElement;
const detailText = document.getElementById("detailText") as HTMLDivElement;
const bindBtn = document.getElementById("bindBtn") as HTMLButtonElement;
const reconnectBtn = document.getElementById("reconnectBtn") as HTMLButtonElement;

function render(status: PopupStatusResponse): void {
  dot.className = "dot";

  if (!status.connected || status.role === "disconnected") {
    dot.classList.add("error");
    statusText.textContent = "未连接到 BookmarkBridge.app";
    detailText.textContent =
      status.lastError ?? "请确认 macOS 菜单栏主程序已启动，并已运行 install.sh 注册。";
    bindBtn.hidden = true;
    reconnectBtn.hidden = false;
    return;
  }

  if (status.role === "active") {
    dot.classList.add("active");
    statusText.textContent = "已连接 · 正在同步此配置";
    const names = status.boundProfileDisplayNames?.join("、") || status.boundProfileDisplayName || status.matchedProfileDir || "当前配置";
    detailText.textContent = `已启用同步：${names}`;
    bindBtn.hidden = true;
    reconnectBtn.hidden = true;
    return;
  }

  dot.classList.add("standby");
  statusText.textContent = "待命中（此窗口尚未加入同步）";
  const target = status.boundProfileDisplayNames?.join("、") || status.boundProfileDisplayName || status.boundProfileDir || "未设置";
  const selfDir = status.matchedProfileDir ? `当前窗口：${status.matchedProfileDir}；` : "";
  detailText.textContent = `${selfDir}已启用：${target}`;
  bindBtn.hidden = false;
  bindBtn.disabled = false;
  reconnectBtn.hidden = true;
}

async function refresh(): Promise<void> {
  const status = (await chrome.runtime.sendMessage({
    cmd: "get_status",
  })) as PopupStatusResponse;
  render(status);
}

bindBtn.addEventListener("click", async () => {
  bindBtn.disabled = true;
  bindBtn.textContent = "正在加入同步列表...";
  await chrome.runtime.sendMessage({ cmd: "bind_current_profile" });
  setTimeout(() => {
    bindBtn.textContent = "将当前窗口加入同步列表";
    void refresh();
  }, 350);
});

reconnectBtn.addEventListener("click", async () => {
  reconnectBtn.disabled = true;
  await chrome.runtime.sendMessage({ cmd: "reconnect" });
  setTimeout(() => {
    reconnectBtn.disabled = false;
    void refresh();
  }, 500);
});

void refresh();
