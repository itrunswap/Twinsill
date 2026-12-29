import { Moon, ShieldCheck, Sun } from "lucide-react";
import { Icon } from "./ui.tsx";

export type Theme = "obsidian" | "porcelain";

export function Brand() {
  return (
    <div className="brand">
      <img src="/twinsill.svg" width={32} height={32} alt="邻窗" />
      <strong>Twinsill</strong>
      <span>OPS</span>
    </div>
  );
}

export function HeaderTools({ theme, toggle }: { theme: Theme; toggle: () => void }) {
  const dark = theme === "obsidian";
  const text = dark ? "切换到浅色主题" : "切换到深色主题";
  return (
    <div className="tools">
      <div className="compliance" title="E2EE 合规 · 仅元数据可见，不可远控与读密">
        <Icon glyph={ShieldCheck} size={17} />
        <span>
          E2EE 合规<span className="compliance-detail"> · 仅元数据可见，不可远控与读密</span>
        </span>
      </div>
      <span className="divider" />
      <button className="icon-button" aria-label={text} title={text} onClick={toggle}>
        <Icon glyph={dark ? Sun : Moon} size={19} />
      </button>
    </div>
  );
}

// Layered window mark on an isometric grid. All paint servers are local to this SVG.
export function WindowStack() {
  const plate =
    "M-164 -7 -13 -86 Q0 -93 13 -86 L164 -7 Q178 0 164 7 L13 86 Q0 93 -13 86 L-164 7 Q-178 0 -164 -7Z";
  return (
    <svg className="window-stack" aria-hidden="true" viewBox="-300 -250 600 480" fill="none">
      <defs>
        <linearGradient id="plate" x1="0" y1="0" x2="1" y2="1">
          <stop stopColor="currentColor" stopOpacity=".26" />
          <stop offset=".55" stopColor="currentColor" stopOpacity=".035" />
          <stop offset="1" stopColor="currentColor" stopOpacity=".17" />
        </linearGradient>
        <linearGradient id="edge">
          <stop stopColor="currentColor" stopOpacity=".28" />
          <stop offset=".48" stopColor="currentColor" />
          <stop offset="1" stopColor="currentColor" stopOpacity=".45" />
        </linearGradient>
        <radialGradient id="glow">
          <stop stopColor="currentColor" stopOpacity=".19" />
          <stop offset="1" stopColor="currentColor" stopOpacity="0" />
        </radialGradient>
        <pattern id="mesh" width="80" height="42" patternUnits="userSpaceOnUse">
          <path
            d="M0 0 80 42M80 0 0 42"
            stroke="currentColor"
            strokeOpacity=".21"
            strokeWidth=".65"
          />
        </pattern>
      </defs>
      <path
        d="M0 -250V230M-296 -155 296 155M-296 155 296 -155M-170 -110V135M170 -110V135"
        stroke="currentColor"
        strokeDasharray="3 6"
        opacity=".44"
      />
      <ellipse rx="280" ry="193" fill="url(#glow)" />
      {[92, 36, -20, -76].map((y, i) => (
        <g key={y} transform={`translate(0 ${y})`} opacity={0.36 + i * 0.21}>
          <path d={plate} fill="var(--art-base)" />
          <path d={plate} stroke="url(#edge)" strokeWidth={i === 3 ? 1.6 : 1} fill="url(#plate)" />
          <path d={plate} fill="url(#mesh)" />
          <path
            d="m-170 1v8q0 4 7 8l150 79q13 7 26 0l150-79q7-4 7-8v-8"
            stroke="url(#edge)"
            strokeWidth="1.2"
          />
          <path d="M-48 76 -13 94 Q0 101 13 94L48 76" stroke="currentColor" strokeWidth="2" />
        </g>
      ))}
      <g transform="translate(0 -80) matrix(2.8 1.47 -2.8 1.47 0 0) translate(-18 -18)">
        <path fill="#f59e0b" d="M4 9 16 4v24L4 33z" />
        <path fill="#fbbf24" d="m20 8 12-5v24l-12 5z" />
      </g>
      {[
        [-225, -118],
        [-223, 117],
        [215, -113],
        [215, 113],
        [0, 188],
        [0, -200],
      ].map(([x, y]) => (
        <g key={x + ":" + y} transform={`translate(${x} ${y})`}>
          <circle stroke="currentColor" r="6" opacity=".35" />
          <circle fill="currentColor" r="2.5" />
        </g>
      ))}
    </svg>
  );
}
