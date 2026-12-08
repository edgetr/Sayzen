import { StrictMode } from "react";
import { createRoot } from "react-dom/client";
import "./styles/index.css";
import "./lib/i18n";
import { App } from "./app/App";
import { installWindowDragging } from "./app/drag";
import { installSystemGlass } from "./app/glass";
import { NavigationProvider } from "./app/navigation";
import { SettingsProvider } from "./lib/settings";
import { SharedNotesProvider } from "./lib/shared";
import { ConfirmProvider, ToastProvider } from "./ui";

installWindowDragging();
installSystemGlass();

createRoot(document.getElementById("root")!).render(
  <StrictMode>
    <SettingsProvider>
      <NavigationProvider>
        <ToastProvider>
          <ConfirmProvider>
            <SharedNotesProvider>
              <App />
            </SharedNotesProvider>
          </ConfirmProvider>
        </ToastProvider>
      </NavigationProvider>
    </SettingsProvider>
  </StrictMode>,
);
