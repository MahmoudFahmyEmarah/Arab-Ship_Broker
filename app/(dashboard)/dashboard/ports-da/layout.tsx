// Every Ports page renders inside an `.asb-ds` root and relies on the design-system
// stylesheet for its `--ds-*` variables and `.asb-sr-only`. Only the estimator and the
// agent portal imported it, so a Ports page opened directly (directory, map, hub, port
// record, port settings, agent page, tariff packs, tariff layouts) lost its colours and
// showed its screen-reader-only text. Importing it here covers the whole section.
import "@/components/design-system/asb-ds.css";

export default function PortsDaLayout({ children }: { children: React.ReactNode }) {
  return children;
}
