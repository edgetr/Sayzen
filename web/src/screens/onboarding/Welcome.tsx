import { useTranslation } from "react-i18next";
import { Button } from "@/ui";
import { Intro, StepFooter } from "./parts";
import type { StepProps } from "./index";

export function Welcome({ next }: StepProps) {
  const { t } = useTranslation("onboarding");
  return (
    <Intro title={t("welcome.title")} footer={<StepFooter><Button variant="primary" onClick={next}>{t("welcome.start")}</Button></StepFooter>}>
      <p className="mt-3 text-[15px] text-muted">{t("welcome.description")}</p>
    </Intro>
  );
}
