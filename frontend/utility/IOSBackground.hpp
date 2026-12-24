#pragma once

#include <functional>

namespace IOSBackground {
void Begin();
void End();
void SetRemoteControl(bool active);
bool GPUSupported();
void SetExpirationHandler(std::function<void()> handler);
} // namespace IOSBackground
