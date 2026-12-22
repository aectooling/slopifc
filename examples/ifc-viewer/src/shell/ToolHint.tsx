import * as Tooltip from '@radix-ui/react-tooltip'
import type { ReactElement } from 'react'
import { command, keyLabel } from '../lib/commands'
import { useUiStore } from '../stores/ui-store'

/** Keys a tool adds while it is active, shown in its hint. */
export type HintKeys = readonly (readonly [keys: string, action: string])[]

/** A toolbar button's hint: its name, its key and what it is for. It waits for open menus to close. */
export default function ToolHint({ id, name, text, keys, above, children }: { id?: string; name?: string; text?: string; keys?: HintKeys; above: number; children: ReactElement }) {
  const busy = useUiStore(state => state.popover !== null)
  const item = id ? command(id) : undefined
  return <Tooltip.Root open={busy ? false : undefined}>
    <Tooltip.Trigger asChild>{children}</Tooltip.Trigger>
    <Tooltip.Portal><Tooltip.Content side="top" sideOffset={above} collisionPadding={8} className="tool-hint">
      <div className="head"><strong>{name ?? item?.label}</strong>{item?.key && <kbd>{keyLabel(item.key)}</kbd>}</div>
      <p>{text ?? item?.hint}</p>
      {keys && <dl>{keys.map(([key, action]) => <div key={key}><dt>{key}</dt><dd>{action}</dd></div>)}</dl>}
    </Tooltip.Content></Tooltip.Portal>
  </Tooltip.Root>
}
