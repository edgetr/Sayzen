import { useTranslation } from "react-i18next";
import { RiArrowRightLine } from "@remixicon/react";
import { Button, Feature } from "@/ui";
import { StepFooter } from "./parts";
import type { StepProps } from "./index";

export function Welcome({ next }: StepProps) {
  const { t } = useTranslation("onboarding");

  return (
    <div className="flex min-h-full flex-1 flex-col gap-8">
      <Feature className="flex min-h-[360px] flex-1 flex-col !p-10 [&>div:last-child]:flex-1">
        <div className="sz-label">{t("welcome.label")}</div>
        <div>
          <h1 className="max-w-[18ch] text-[36px] leading-[1.12] font-semibold tracking-[-0.025em] text-ink">{t("welcome.title")}</h1>
          <p className="mt-3 max-w-[46ch] text-[15px] text-muted">{t("welcome.description")}</p>
        </div>
      </Feature>
      <StepFooter>
        <span className="sz-label mr-3">{t("welcome.duration")}</span>
        <Button variant="primary" onClick={next} icon={<RiArrowRightLine size={16} />} className="flex-row-reverse">{t("welcome.start")}</Button>
      </StepFooter>
    </div>
  );
}
