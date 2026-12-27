import { useCallback, useEffect, useMemo, useState } from 'react'
import {
  Activity,
  AlertCircle,
  CheckCircle2,
  ChevronDown,
  ChevronUp,
  Cpu,
  Globe,
  HardDrive,
  Loader2,
  Lock,
  Plus,
  RefreshCw,
  Shield,
  ShieldAlert,
  ShieldCheck,
  ShieldOff,
  Trash2,
} from 'lucide-react'

import {
  getCageDevices,
  getNetworkClients,
  triggerCageCheck,
  updateCageDevices,
  type CageDevice,
  type CageDNSGateStats,
  type CageGateDeviceStatus,
  type CageGateState,
  type NetworkClient,
  type PublishNode,
} from '../api/client'
import { InlineNotice, SectionCard } from './ui'

// ─── VM OUI Detection (mirrors backend handler_network_clients.go) ─────────

function detectVMVendor(mac?: string, hostname?: string, serverVendor?: string): string {
  if (serverVendor) return serverVendor
  const m = (mac ?? '').trim().toLowerCase()
  if (m.length >= 8) {
    const oui = m.slice(0, 8)
    if (oui === '52:54:00' || oui === '54:52:00' || oui === 'fe:54:00') return 'QEMU/KVM'
    if (oui === '00:05:69' || oui === '00:0c:29' || oui === '00:1c:14' || oui === '00:50:56') return 'VMware'
    if (oui === '08:00:27' || oui === '0a:00:27') return 'VirtualBox'
    if (oui === '00:15:5d') return 'Hyper-V'
    if (oui === '00:1c:42') return 'Parallels'
    if (oui === '00:16:3e') return 'Xen'
    const firstByte = Number.parseInt(m.slice(0, 2), 16)
    const isLocallyAdmin = Number.isFinite(firstByte) && (firstByte & 0x02) !== 0 && (firstByte & 0x01) === 0
    const h = (hostname ?? '').toLowerCase()
    if (isLocallyAdmin && /(virt|utm|tart|orb|vm|agent|cage|claude)/.test(h)) {
      return 'Apple Virt'
    }
  }
  return ''
}

function cageGroupNameForDevice(d: Pick<CageDevice, 'name' | 'hostname' | 'ip'>): string {
  const label = (d.name || d.hostname || d.ip || 'vm').trim().replace(/,/g, '-')
  return `🔒 Cage-${label}`
}

function buildCageRulesPreview(devices: CageDevice[]): string[] {
  const enabled = devices.filter((d) => d.enabled && d.ip.trim() && d.locked_proxy.trim())
  const rules: string[] = []
  for (const d of enabled) {
    const src = `SRC-IP-CIDR,${d.ip.trim()}/32`
    const group = cageGroupNameForDevice(d)
    rules.push(
      `AND,((${src}),(IP-CIDR,192.168.0.0/16,no-resolve)),REJECT-DROP`,
      `AND,((${src}),(IP-CIDR,10.0.0.0/8,no-resolve)),REJECT-DROP`,
      `AND,((${src}),(IP-CIDR,172.16.0.0/12,no-resolve)),REJECT-DROP`,
      `AND,((${src}),(IP-CIDR,100.64.0.0/10,no-resolve)),REJECT-DROP`,
      `AND,((${src}),(IP-CIDR,169.254.0.0/16,no-resolve)),REJECT-DROP`,
      `AND,((${src}),(NETWORK,UDP)),REJECT-DROP`,
      `AND,((${src}),(IP-CIDR6,::/0,no-resolve)),REJECT-DROP`,
      `AND,((${src}),(DST-PORT,853)),REJECT-DROP`,
      `AND,((${src}),(DOMAIN-SUFFIX,doh.pub)),REJECT-DROP`,
      `AND,((${src}),(DOMAIN-SUFFIX,alidns.com)),REJECT-DROP`,
      `AND,((${src}),(DST-PORT,25)),REJECT-DROP`,
      `AND,((${src}),(DST-PORT,135)),REJECT-DROP`,
      `AND,((${src}),(DST-PORT,139)),REJECT-DROP`,
      `AND,((${src}),(DST-PORT,445)),REJECT-DROP`,
      `${src},${group},no-resolve`,
    )
  }
  return rules
}

function makeCageDeviceID(mac: string, ip: string): string {
  const cleanMAC = mac.trim().toLowerCase().replace(/[^a-f0-9]/g, '')
  if (cleanMAC) return `cage_${cleanMAC}`
  return `cage_${ip.trim().replace(/\./g, '_')}`
}

function isIPv4(ip: string): boolean {
  const parts = ip.trim().split('.')
  if (parts.length !== 4) return false
  return parts.every((p) => /^\d+$/.test(p) && Number(p) >= 0 && Number(p) <= 255)
}

export function GateBadge({ state }: { state?: CageGateState }) {
  const s = state ?? 'closed'
  if (s === 'open') {
    return (
      <span className="inline-flex items-center gap-1 rounded-full border border-emerald-400/35 bg-emerald-500/15 px-2 py-0.5 text-[10px] font-bold uppercase tracking-wider text-emerald-300">
        <ShieldCheck size={11} />
        OPEN
      </span>
    )
  }
  if (s === 'checking') {
    return (
      <span className="inline-flex items-center gap-1 rounded-full border border-amber-400/35 bg-amber-500/15 px-2 py-0.5 text-[10px] font-bold uppercase tracking-wider text-amber-300">
        <Loader2 size={11} className="animate-spin" />
        CHECKING
      </span>
    )
  }
  return (
    <span className="inline-flex items-center gap-1 rounded-full border border-rose-400/35 bg-rose-500/15 px-2 py-0.5 text-[10px] font-bold uppercase tracking-wider text-rose-300">
      <ShieldOff size={11} />
      CLOSED
    </span>
  )
}

// ─── Publish Wizard Step 2: Cage Mode Section ──────────────────────────────

interface PublishCageSectionProps {
  selectedNodes: PublishNode[]
  cageDevices: CageDevice[]
  onChange: (devices: CageDevice[]) => void
}

export function PublishCageSection({
  selectedNodes,
  cageDevices,
  onChange,
}: PublishCageSectionProps) {
  const [clients, setClients] = useState<NetworkClient[]>([])
  const [loadingClients, setLoadingClients] = useState(false)
  const [clientsErr, setClientsErr] = useState('')
  const [showPreview, setShowPreview] = useState(false)
  const [showManualAdd, setShowManualAdd] = useState(false)
  const [manualName, setManualName] = useState('')
  const [manualIP, setManualIP] = useState('')
  const [manualMAC, setManualMAC] = useState('')
  const [manualErr, setManualErr] = useState('')

  const availableNodeNames = useMemo(
    () => selectedNodes.map((n) => n.name).filter((name) => name.trim() !== ''),
    [selectedNodes],
  )

  const loadClients = useCallback(async () => {
    setLoadingClients(true)
    setClientsErr('')
    try {
      const data = await getNetworkClients()
      setClients((data.clients ?? []).filter((c) => isIPv4(c.ip)))
    } catch (err) {
      setClientsErr(err instanceof Error ? err.message : '扫描局域网设备失败')
    } finally {
      setLoadingClients(false)
    }
  }, [])

  useEffect(() => {
    let active = true
    void getNetworkClients()
      .then((data) => {
        if (active) setClients((data.clients ?? []).filter((c) => isIPv4(c.ip)))
      })
      .catch((err) => {
        if (active) setClientsErr(err instanceof Error ? err.message : '扫描局域网设备失败')
      })
    return () => { active = false }
  }, [])

  // Keep locked_proxy valid if user unchecks a previously chosen node in Step 2.
  useEffect(() => {
    if (cageDevices.length === 0) return
    const validSet = new Set(availableNodeNames)
    let changed = false
    const next = cageDevices.map((d) => {
      if (d.enabled && d.locked_proxy && !validSet.has(d.locked_proxy)) {
        changed = true
        return { ...d, locked_proxy: availableNodeNames[0] ?? '' }
      }
      return d
    })
    if (changed) onChange(next)
  }, [availableNodeNames, cageDevices, onChange])

  const cageByIP = useMemo(() => {
    const map = new Map<string, CageDevice>()
    for (const d of cageDevices) map.set(d.ip.trim(), d)
    return map
  }, [cageDevices])

  // Merge scanned LAN clients + any manual/persisted Cage devices not in current ARP/DHCP scan.
  const mergedRows = useMemo(() => {
    const rows: Array<{
      ip: string
      mac: string
      hostname: string
      vmVendor: string
      source: string
      manual?: boolean
    }> = []
    const seen = new Set<string>()
    for (const c of clients) {
      seen.add(c.ip)
      rows.push({
        ip: c.ip,
        mac: c.mac ?? '',
        hostname: c.hostname ?? '',
        vmVendor: detectVMVendor(c.mac, c.hostname, c.vm_vendor),
        source: c.source ?? 'lan',
      })
    }
    for (const d of cageDevices) {
      if (seen.has(d.ip)) continue
      seen.add(d.ip)
      rows.push({
        ip: d.ip,
        mac: d.mac ?? '',
        hostname: d.hostname || d.name || '',
        vmVendor: detectVMVendor(d.mac, d.hostname || d.name),
        source: 'manual',
        manual: true,
      })
    }
    // Sort: VM-detected devices first, then enabled Cage devices, then IPv4 order.
    rows.sort((a, b) => {
      const aCage = cageByIP.get(a.ip)?.enabled ? 1 : 0
      const bCage = cageByIP.get(b.ip)?.enabled ? 1 : 0
      if (aCage !== bCage) return bCage - aCage
      const aVM = a.vmVendor ? 1 : 0
      const bVM = b.vmVendor ? 1 : 0
      if (aVM !== bVM) return bVM - aVM
      return a.ip.localeCompare(b.ip, undefined, { numeric: true })
    })
    return rows
  }, [clients, cageDevices, cageByIP])

  const enabledDevices = useMemo(() => cageDevices.filter((d) => d.enabled), [cageDevices])
  const previewRules = useMemo(() => buildCageRulesPreview(cageDevices), [cageDevices])

  const toggleDeviceCage = (row: { ip: string; mac: string; hostname: string }) => {
    const existing = cageByIP.get(row.ip)
    if (existing && existing.enabled) {
      onChange(cageDevices.filter((d) => d.ip !== row.ip))
      return
    }
    const defaultProxy = availableNodeNames[0] ?? ''
    const nextDevice: CageDevice = {
      id: existing?.id || makeCageDeviceID(row.mac, row.ip),
      name: existing?.name || row.hostname || row.ip,
      hostname: row.hostname,
      mac: row.mac,
      ip: row.ip,
      locked_proxy: existing?.locked_proxy && availableNodeNames.includes(existing.locked_proxy)
        ? existing.locked_proxy
        : defaultProxy,
      enabled: true,
      gate_state: 'closed',
    }
    onChange([...cageDevices.filter((d) => d.ip !== row.ip), nextDevice])
  }

  const setDeviceProxy = (ip: string, proxyName: string) => {
    onChange(
      cageDevices.map((d) => (d.ip === ip ? { ...d, locked_proxy: proxyName } : d)),
    )
  }

  const handleAddManual = () => {
    setManualErr('')
    const ip = manualIP.trim()
    const mac = manualMAC.trim().toLowerCase()
    const name = manualName.trim() || ip
    if (!isIPv4(ip)) {
      setManualErr('请输入有效的 IPv4 地址（例如 192.168.1.50）')
      return
    }
    if (mac && !/^([0-9a-f]{2}:){5}[0-9a-f]{2}$/.test(mac)) {
      setManualErr('MAC 地址格式应为 xx:xx:xx:xx:xx:xx（留空则跳过静态 DHCP 绑定）')
      return
    }
    const defaultProxy = availableNodeNames[0] ?? ''
    const nextDevice: CageDevice = {
      id: makeCageDeviceID(mac, ip),
      name,
      hostname: name,
      mac,
      ip,
      locked_proxy: defaultProxy,
      enabled: true,
      gate_state: 'closed',
    }
    onChange([...cageDevices.filter((d) => d.ip !== ip), nextDevice])
    setManualName('')
    setManualIP('')
    setManualMAC('')
    setShowManualAdd(false)
  }

  return (
    <div className="rounded-xl border border-violet-400/30 bg-gradient-to-br from-violet-500/[0.11] via-purple-500/[0.06] to-slate-950/50 p-3.5 space-y-3">
      {/* Header */}
      <div className="flex flex-wrap items-start justify-between gap-2">
        <div className="flex items-start gap-2.5">
          <div className="mt-0.5 flex h-8 w-8 flex-shrink-0 items-center justify-center rounded-lg border border-violet-400/35 bg-violet-500/20 text-violet-200">
            <Shield size={16} />
          </div>
          <div>
            <div className="flex flex-wrap items-center gap-2">
              <p className="text-xs font-bold tracking-wide text-violet-100">
                AI Agent 虚拟机严格隔离（Cage 模式）
              </p>
              <span className="rounded-full border border-violet-400/35 bg-violet-500/20 px-2 py-px text-[10px] font-semibold text-violet-200">
                1:1 Claude Cage
              </span>
              {enabledDevices.length > 0 && (
                <span className="rounded-full bg-emerald-500/20 px-2 py-px text-[10px] font-semibold text-emerald-300">
                  已隔离 {enabledDevices.length} 台
                </span>
              )}
            </div>
            <p className="mt-0.5 text-[11px] leading-relaxed text-slate-300/75">
              为桥接接入的 AI Agent VM 开启路由器级零泄漏隔离，完全不影响家庭其他设备的 fake-ip 与国内直连。
            </p>
          </div>
        </div>
        <div className="flex items-center gap-1.5">
          <button
            type="button"
            className="btn-ghost h-7 px-2.5 text-[11px]"
            onClick={() => setShowManualAdd((v) => !v)}
          >
            <Plus size={12} />
            手动添加
          </button>
          <button
            type="button"
            className="btn-ghost h-7 px-2.5 text-[11px]"
            onClick={() => { void loadClients() }}
            disabled={loadingClients}
          >
            <RefreshCw size={12} className={loadingClients ? 'animate-spin' : ''} />
            扫描设备
          </button>
        </div>
      </div>

      {/* 3-Pillar Router Interlock Explanation */}
      <div className="grid gap-2 sm:grid-cols-3 text-[11px]">
        <div className="rounded-lg border border-violet-400/20 bg-black/25 px-2.5 py-2">
          <div className="flex items-center gap-1.5 font-semibold text-violet-200">
            <HardDrive size={12} className="text-violet-300" />
            静态 DHCP 锁 IP
          </div>
          <p className="mt-1 text-slate-400 leading-snug">
            自动写入 OpenWrt UCI 静态租约，固定 MAC → IP 防止漂移。
          </p>
        </div>
        <div className="rounded-lg border border-violet-400/20 bg-black/25 px-2.5 py-2">
          <div className="flex items-center gap-1.5 font-semibold text-violet-200">
            <Globe size={12} className="text-violet-300" />
            独立 Cage DNS Gate (:1054)
          </div>
          <p className="mt-1 text-slate-400 leading-snug">
            屏蔽 AAAA，所有查询经锁定节点 DoH 解析，绝不进共享 :1053 与 fake-ip。
          </p>
        </div>
        <div className="rounded-lg border border-violet-400/20 bg-black/25 px-2.5 py-2">
          <div className="flex items-center gap-1.5 font-semibold text-violet-200">
            <Lock size={12} className="text-violet-300" />
            nftables Fail-Closed
          </div>
          <p className="mt-1 text-slate-400 leading-snug">
            禁管理面/内网/UDP/IPv6，核心停止或自检失败立即断网防直连泄漏。
          </p>
        </div>
      </div>

      {availableNodeNames.length === 0 && (
        <div className="flex items-center gap-2 rounded-lg border border-amber-400/30 bg-amber-500/10 px-3 py-2 text-xs text-amber-200">
          <AlertCircle size={13} className="shrink-0" />
          请先在上方勾选至少 1 个代理节点，再为 Cage 设备指定单一固定出口节点（严禁 DIRECT / 自动选择）。
        </div>
      )}

      {clientsErr && (
        <div className="flex items-center gap-2 rounded-lg border border-amber-400/25 bg-amber-500/10 px-3 py-2 text-[11px] text-amber-200">
          <AlertCircle size={12} className="shrink-0" />
          局域网扫描提示：{clientsErr}（可点击「手动添加」录入 VM IP 与 MAC）
        </div>
      )}

      {/* Manual add inline form */}
      {showManualAdd && (
        <div className="rounded-lg border border-violet-400/25 bg-black/30 p-3 space-y-2">
          <p className="text-[11px] font-semibold text-violet-200">手动录入 Agent VM 设备</p>
          <div className="grid gap-2 sm:grid-cols-3">
            <input
              className="glass-input h-8 text-xs"
              placeholder="设备名称（如 claude-vm）"
              value={manualName}
              onChange={(e) => setManualName(e.target.value)}
            />
            <input
              className="glass-input h-8 font-mono text-xs"
              placeholder="IPv4（如 192.168.1.50）"
              value={manualIP}
              onChange={(e) => setManualIP(e.target.value)}
            />
            <input
              className="glass-input h-8 font-mono text-xs"
              placeholder="MAC（可选，如 52:54:00:xx:xx:xx）"
              value={manualMAC}
              onChange={(e) => setManualMAC(e.target.value)}
            />
          </div>
          {manualErr && <p className="text-[11px] text-rose-300">{manualErr}</p>}
          <div className="flex justify-end gap-2">
            <button type="button" className="btn-ghost h-7 px-2.5 text-xs" onClick={() => setShowManualAdd(false)}>
              取消
            </button>
            <button type="button" className="btn-primary h-7 px-3 text-xs" onClick={handleAddManual}>
              添加并开启 Cage
            </button>
          </div>
        </div>
      )}

      {/* LAN Devices list */}
      {loadingClients && mergedRows.length === 0 ? (
        <div className="flex items-center justify-center gap-2 py-4 text-xs text-muted">
          <Loader2 size={14} className="animate-spin text-violet-300" />
          正在扫描路由器局域网在线与租约设备…
        </div>
      ) : mergedRows.length === 0 ? (
        <div className="rounded-lg border border-dashed border-violet-400/25 bg-black/20 px-3 py-4 text-center text-xs text-muted">
          未扫描到局域网在线设备（非 OpenWrt 或无 DHCP 租约），可点击右上角「手动添加」指定 VM。
        </div>
      ) : (
        <div className="max-h-[240px] space-y-1.5 overflow-y-auto pr-1">
          {mergedRows.map((row) => {
            const cageEntry = cageByIP.get(row.ip)
            const enabled = Boolean(cageEntry?.enabled)
            return (
              <div
                key={row.ip}
                className={[
                  'flex flex-col gap-2 rounded-lg border px-3 py-2 text-xs transition-all sm:flex-row sm:items-center sm:justify-between',
                  enabled
                    ? 'border-violet-400/50 bg-violet-500/15'
                    : 'border-white/10 bg-black/25 hover:border-white/20',
                ].join(' ')}
              >
                <label className="flex min-w-0 flex-1 cursor-pointer items-center gap-2.5">
                  <input
                    type="checkbox"
                    className="h-3.5 w-3.5 flex-shrink-0 rounded border-violet-300/40 bg-transparent text-violet-400"
                    checked={enabled}
                    onChange={() => toggleDeviceCage(row)}
                  />
                  <div className="min-w-0 flex-1">
                    <div className="flex flex-wrap items-center gap-1.5">
                      <span className="truncate font-semibold text-slate-100">
                        {row.hostname || '未命名设备'}
                      </span>
                      {row.vmVendor && (
                        <span className="inline-flex items-center gap-1 rounded border border-violet-400/40 bg-violet-500/20 px-1.5 py-px text-[10px] font-semibold text-violet-200">
                          <Cpu size={10} />
                          {row.vmVendor}
                        </span>
                      )}
                      {row.manual && (
                        <span className="rounded bg-white/10 px-1.5 py-px text-[10px] text-slate-300">
                          手动
                        </span>
                      )}
                    </div>
                    <div className="mt-0.5 flex flex-wrap items-center gap-x-2.5 font-mono text-[11px] text-slate-400">
                      <span>{row.ip}</span>
                      {row.mac && <span>{row.mac}</span>}
                    </div>
                  </div>
                </label>

                {enabled && (
                  <div className="flex items-center gap-2 sm:w-[230px]">
                    <select
                      className="theme-select glass-input h-7 min-h-[28px] w-full text-[11px]"
                      value={cageEntry?.locked_proxy ?? ''}
                      onChange={(e) => setDeviceProxy(row.ip, e.target.value)}
                      disabled={availableNodeNames.length === 0}
                    >
                      {availableNodeNames.length === 0 ? (
                        <option value="">请先在上方勾选节点</option>
                      ) : (
                        <>
                          {!cageEntry?.locked_proxy && <option value="">选择单一固定出口节点</option>}
                          {availableNodeNames.map((nodeName) => (
                            <option key={nodeName} value={nodeName}>
                              🔒 {nodeName}
                            </option>
                          ))}
                        </>
                      )}
                    </select>
                  </div>
                )}
              </div>
            )
          })}
        </div>
      )}

      {/* Live Cage Rule Preview */}
      {enabledDevices.length > 0 && (
        <div className="rounded-lg border border-violet-400/25 bg-black/30">
          <button
            type="button"
            className="flex w-full items-center justify-between px-3 py-2 text-left text-[11px] font-semibold text-violet-200 hover:text-violet-100"
            onClick={() => setShowPreview((v) => !v)}
          >
            <span className="flex items-center gap-1.5">
              <ShieldCheck size={12} className="text-violet-300" />
              实时 Cage 顶置规则预览（共 {previewRules.length} 条规则，位于所有 CN/LAN/DIRECT 之前）
            </span>
            {showPreview ? <ChevronUp size={13} /> : <ChevronDown size={13} />}
          </button>
          {showPreview && (
            <div className="max-h-[180px] overflow-auto border-t border-violet-400/15 p-2.5 font-mono text-[10.5px] leading-relaxed text-violet-200/90">
              {enabledDevices.map((d) => (
                <div key={d.ip} className="mb-1 text-emerald-300">
                  # 策略组: {cageGroupNameForDevice(d)} → [{d.locked_proxy || '⚠️ 未选节点'}, REJECT-DROP] (严禁 DIRECT/自动选择)
                </div>
              ))}
              {previewRules.map((line, i) => (
                <div key={i} className="whitespace-pre text-violet-200/85">
                  - {line}
                </div>
              ))}
            </div>
          )}
        </div>
      )}
    </div>
  )
}

// ─── Live Cage Status & Self-Check Dashboard Panel ─────────────────────────

interface CageStatusSectionProps {
  compactIfEmpty?: boolean
}

export function CageStatusSection({ compactIfEmpty = false }: CageStatusSectionProps) {
  const [devices, setDevices] = useState<CageDevice[]>([])
  const [statuses, setStatuses] = useState<CageGateDeviceStatus[]>([])
  const [dnsGate, setDNSGate] = useState<CageDNSGateStats | null>(null)
  const [firewallApplied, setFirewallApplied] = useState(false)
  const [cageDNSPort, setCageDNSPort] = useState(1054)
  const [loading, setLoading] = useState(true)
  const [checkingID, setCheckingID] = useState<string | null>(null)
  const [notice, setNotice] = useState<{ tone: 'success' | 'warning' | 'danger' | 'info'; title: string; text: string } | null>(null)

  const refresh = useCallback(async () => {
    try {
      const data = await getCageDevices()
      setDevices(data.devices ?? [])
      setStatuses(data.statuses ?? [])
      setDNSGate(data.dns_gate ?? null)
      setFirewallApplied(Boolean(data.firewall_applied))
      setCageDNSPort(data.cage_dns_port || 1054)
    } catch {
      // keep silent on initial poll failure
    } finally {
      setLoading(false)
    }
  }, [])

  useEffect(() => {
    let active = true
    const fetchSnapshot = () => {
      void getCageDevices()
        .then((data) => {
          if (!active) return
          setDevices(data.devices ?? [])
          setStatuses(data.statuses ?? [])
          setDNSGate(data.dns_gate ?? null)
          setFirewallApplied(Boolean(data.firewall_applied))
          setCageDNSPort(data.cage_dns_port || 1054)
        })
        .catch(() => { /* keep silent on initial poll failure */ })
        .finally(() => {
          if (active) setLoading(false)
        })
    }
    fetchSnapshot()
    const timer = setInterval(fetchSnapshot, 8000)
    return () => {
      active = false
      clearInterval(timer)
    }
  }, [])

  const statusByID = useMemo(() => {
    const map = new Map<string, CageGateDeviceStatus>()
    for (const s of statuses) map.set(s.device_id, s)
    return map
  }, [statuses])

  const handleCheck = async (deviceID?: string) => {
    setCheckingID(deviceID || '__all__')
    setNotice(null)
    try {
      const res = await triggerCageCheck(deviceID)
      setStatuses(res.statuses ?? [])
      setDevices(res.devices ?? [])
      setDNSGate(res.dns_gate ?? null)
      setFirewallApplied(Boolean(res.firewall_applied))
      const openCount = (res.statuses ?? []).filter((s) => s.state === 'open').length
      const totalCount = (res.statuses ?? []).length
      setNotice({
        tone: openCount === totalCount && totalCount > 0 ? 'success' : 'warning',
        title: 'EgressGate 自检完成',
        text: `当前 ${openCount} / ${totalCount} 台 Cage 设备处于 OPEN 放行状态（未通过项保持 CLOSED Fail-Closed）。`,
      })
    } catch (err) {
      setNotice({
        tone: 'danger',
        title: '自检触发失败',
        text: err instanceof Error ? err.message : '请求失败',
      })
    } finally {
      setCheckingID(null)
    }
  }

  const handleRemoveDevice = async (id: string) => {
    if (!confirm('确认移除此设备的 Cage 隔离模式？移除后该设备会先断网约 2 分钟以防真实 IP 泄漏，随后恢复普通路由，并清理静态 DHCP 绑定。')) return
    setNotice(null)
    try {
      const next = devices.filter((d) => d.id !== id)
      const res = await updateCageDevices(next)
      setDevices(res.devices ?? next)
      await refresh()
      setNotice({ tone: 'success', title: '已更新 Cage 设备列表', text: res.warning || (res.quarantine?.length ? '已同步配置。被移除的设备会断网约 2 分钟，随后恢复普通路由。' : '已同步配置与防火墙规则。') })
    } catch (err) {
      setNotice({
        tone: 'danger',
        title: '移除失败',
        text: err instanceof Error ? err.message : '请求失败',
      })
    }
  }

  if (!loading && compactIfEmpty && devices.length === 0) {
    return null
  }

  return (
    <SectionCard
      title="AI Agent 隔离笼（Cage 模式）实时状态"
      description="独立 Cage DNS Gate + OpenWrt 静态 DHCP + nftables Fail-Closed + EgressGate 租约自检。"
      actions={(
        <div className="flex items-center gap-2">
          <button
            type="button"
            className="btn-ghost h-8 px-2.5 text-xs"
            onClick={() => { void refresh() }}
          >
            <RefreshCw size={13} />
            刷新
          </button>
          {devices.length > 0 && (
            <button
              type="button"
              className="btn-primary h-8 px-3 text-xs flex items-center gap-1.5"
              onClick={() => { void handleCheck() }}
              disabled={checkingID !== null}
            >
              {checkingID === '__all__' ? <Loader2 size={13} className="animate-spin" /> : <Activity size={13} />}
              一键全部自检
            </button>
          )}
        </div>
      )}
    >
      <div className="space-y-4">
        {/* Runtime subsystem health strip */}
        <div className="grid gap-2.5 sm:grid-cols-3 text-xs">
          <div className="flex items-center justify-between rounded-lg border border-violet-400/20 bg-violet-500/[0.06] px-3 py-2.5">
            <div>
              <p className="text-[10px] uppercase tracking-wider text-muted">Cage DNS Gate</p>
              <p className="mt-0.5 font-mono text-slate-100">
                {dnsGate?.running ? dnsGate.listen_addr : `:${cageDNSPort} (待机)`}
              </p>
            </div>
            <span className={dnsGate?.running ? 'badge badge-success' : 'badge badge-muted'}>
              {dnsGate?.running ? '运行中' : '未激活'}
            </span>
          </div>
          <div className="flex items-center justify-between rounded-lg border border-violet-400/20 bg-violet-500/[0.06] px-3 py-2.5">
            <div>
              <p className="text-[10px] uppercase tracking-wider text-muted">DNS 隔离统计</p>
              <p className="mt-0.5 font-mono text-slate-100">
                查询 {dnsGate?.queries_total ?? 0} · 禁 AAAA {dnsGate?.aaaa_blocked ?? 0}
              </p>
            </div>
            <span className="font-mono text-[11px] text-violet-300">
              DoH {dnsGate?.doh_forwarded ?? 0}
            </span>
          </div>
          <div className="flex items-center justify-between rounded-lg border border-violet-400/20 bg-violet-500/[0.06] px-3 py-2.5">
            <div>
              <p className="text-[10px] uppercase tracking-wider text-muted">nftables Fail-Closed</p>
              <p className="mt-0.5 font-mono text-slate-100">table inet clashforge_cage</p>
            </div>
            <span className={firewallApplied ? 'badge badge-success' : 'badge badge-muted'}>
              {firewallApplied ? '已生效' : '未加载'}
            </span>
          </div>
        </div>

        {notice && (
          <InlineNotice tone={notice.tone} title={notice.title}>
            {notice.text}
          </InlineNotice>
        )}

        {loading ? (
          <div className="flex items-center justify-center gap-2 py-6 text-xs text-muted">
            <Loader2 size={14} className="animate-spin text-violet-300" />
            正在读取 Cage 隔离状态…
          </div>
        ) : devices.length === 0 ? (
          <div className="rounded-lg border border-dashed border-violet-400/25 bg-black/20 px-4 py-5 text-center text-xs text-muted">
            当前尚未配置 Cage 隔离设备。前往「订阅定制 → 发布新订阅」第 2 步即可一键扫描局域网 VM 并开启 Cage 严格隔离。
          </div>
        ) : (
          <div className="space-y-2.5">
            {devices.map((dev) => {
              const st = statusByID.get(dev.id)
              const gateState = st?.state ?? dev.gate_state ?? 'closed'
              const vmVendor = detectVMVendor(dev.mac, dev.hostname || dev.name)
              const isChecking = checkingID === dev.id || checkingID === '__all__'
              return (
                <div
                  key={dev.id}
                  className="rounded-xl border border-violet-400/25 bg-black/25 p-3.5 space-y-2.5"
                >
                  <div className="flex flex-wrap items-center justify-between gap-2">
                    <div className="min-w-0">
                      <div className="flex flex-wrap items-center gap-2">
                        <span className="text-sm font-semibold text-white">{dev.name || dev.ip}</span>
                        <GateBadge state={gateState} />
                        {vmVendor && (
                          <span className="inline-flex items-center gap-1 rounded border border-violet-400/35 bg-violet-500/15 px-1.5 py-px text-[10px] font-semibold text-violet-200">
                            <Cpu size={10} />
                            {vmVendor}
                          </span>
                        )}
                        {dev.static_dhcp_locked && (
                          <span className="rounded border border-emerald-400/30 bg-emerald-500/10 px-1.5 py-px text-[10px] text-emerald-300">
                            DHCP 已锁 IP
                          </span>
                        )}
                      </div>
                      <div className="mt-1 flex flex-wrap items-center gap-x-3 gap-y-1 font-mono text-[11px] text-slate-400">
                        <span>IP: {dev.ip}</span>
                        {dev.mac && <span>MAC: {dev.mac}</span>}
                        <span className="text-violet-300">出口: 🔒 {dev.locked_proxy}</span>
                        {dev.listener_port ? <span>Listener: 127.0.0.1:{dev.listener_port}</span> : null}
                        {(st?.exit_ip || dev.exit_ip) && (
                          <span className="text-emerald-300">
                            实测出口: {st?.exit_ip || dev.exit_ip} ({st?.exit_country || dev.exit_country || '—'})
                          </span>
                        )}
                      </div>
                    </div>

                    <div className="flex items-center gap-1.5">
                      <button
                        type="button"
                        className="btn-ghost h-7 px-2.5 text-xs flex items-center gap-1"
                        onClick={() => { void handleCheck(dev.id) }}
                        disabled={checkingID !== null}
                      >
                        {isChecking ? <Loader2 size={12} className="animate-spin" /> : <ShieldCheck size={12} />}
                        一键自检
                      </button>
                      <button
                        type="button"
                        className="btn-icon-sm btn-ghost text-danger hover:bg-danger/10"
                        title="移除 Cage 隔离"
                        onClick={() => { void handleRemoveDevice(dev.id) }}
                      >
                        <Trash2 size={13} />
                      </button>
                    </div>
                  </div>

                  {/* Per-check breakdown when available */}
                  {st?.checks && st.checks.length > 0 && (
                    <div className="grid gap-1.5 sm:grid-cols-2 lg:grid-cols-4">
                      {st.checks.map((chk) => (
                        <div
                          key={chk.name}
                          className={[
                            'flex items-start gap-1.5 rounded-lg border px-2.5 py-1.5 text-[11px]',
                            chk.ok
                              ? 'border-emerald-500/25 bg-emerald-500/[0.07] text-emerald-200'
                              : 'border-rose-500/25 bg-rose-500/[0.07] text-rose-200',
                          ].join(' ')}
                        >
                          {chk.ok
                            ? <CheckCircle2 size={12} className="mt-0.5 shrink-0 text-emerald-400" />
                            : <ShieldAlert size={12} className="mt-0.5 shrink-0 text-rose-400" />}
                          <div className="min-w-0">
                            <p className="font-semibold truncate">{chk.label}</p>
                            <p className="truncate text-[10px] opacity-80" title={chk.error || chk.detail}>
                              {chk.error || chk.detail}
                            </p>
                          </div>
                        </div>
                      ))}
                    </div>
                  )}

                  {(st?.last_error || dev.last_check_error) && gateState !== 'open' && (
                    <p className="text-[11px] text-rose-300/90">
                      Fail-Closed 原因：{st?.last_error || dev.last_check_error}
                    </p>
                  )}
                </div>
              )
            })}
          </div>
        )}
      </div>
    </SectionCard>
  )
}
