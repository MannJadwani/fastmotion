import React from 'react';
import {AbsoluteFill, Composition, registerRoot, staticFile, useCurrentFrame} from 'remotion';

// One hold is longer than the encoder queue. All changes to the upper-left
// picture happen in sibling filter definitions outside the painted subtree.
const Effects = () => {
  const f = useCurrentFrame();
  const stage = Math.floor(f / 16);
  const active = stage === 1;
  const swatch = active ? 0.75 : 0;
  const matrix = (n: number) =>
    '0 0 0 0 ' + n + ' 0 0 0 0 ' + n + ' 0 0 0 0 ' + n + ' 0 0 0 0 1';
  return <AbsoluteFill style={{background:'#eee'}}>
    <svg width={0} height={0} style={{position:'absolute'}}>
      <defs>
        <filter id="paper" x="0%" y="0%" width="100%" height="100%" colorInterpolationFilters="sRGB">
          <feColorMatrix in="SourceGraphic" type="matrix" values={matrix(swatch)} result="dark" />
          <feColorMatrix in="SourceGraphic" type="matrix" values={matrix(1)} result="light" />
          <feComposite in="dark" in2="light" operator="arithmetic" k1={1} result="mask" />
          <feImage href={staticFile('tile.png')} x={0} y={0} width={96} height={64}
            preserveAspectRatio="none" result="paper" />
          <feComposite in="mask" in2="paper" operator="arithmetic" k2={1} k3={1} />
        </filter>
        <filter id="wave" x="0%" y="0%" width="100%" height="100%" colorInterpolationFilters="sRGB">
          <feTurbulence type="fractalNoise" baseFrequency="0.07 0.13" seed={active ? 17 : 4} numOctaves={2} result="warp" />
          <feDisplacementMap in="SourceGraphic" in2="warp" scale={38} xChannelSelector="R" yChannelSelector="G" result="shift" />
          <feConvolveMatrix in="shift" order={3} kernelMatrix="1 2 1 2 4 2 1 2 1" edgeMode="duplicate" />
        </filter>
      </defs>
    </svg>
    <div style={{position:'absolute',left:0,top:0,width:96,height:64,background:'red',filter:'url(#paper)'}} />
    <div style={{position:'absolute',left:108,top:0,width:92,height:64,background:'black',filter:'url(#wave)'}}>
      <svg width={92} height={64} style={{position:'absolute',top:0,left:0}}>
        <path fill="white" d="M0 0L46 0L46 64L0 64Z" />
      </svg>
    </div>
    <div style={{position:'absolute',left:224,top:0,width:96,height:64,background:'#e52524',
      clipPath:active ? 'inset(0 0 0 50%)' : 'inset(0 50% 0 0)'}} />
    <div style={{position:'absolute',left:20,top:98,width:162,height:74,border:'8px solid #1424ca',
      borderRadius:'50%',boxShadow:'0 0 0 4px rgba(0,0,0,.65)'}} />
    <div style={{position:'absolute',left:220,top:92,width:90,height:80,
      background:active ? '#e52524' : '#2366ec',clipPath:'polygon(0 0,100% 0,0 100%)'}} />
  </AbsoluteFill>;
};

// The corners extend past the layout box in both directions.
const Tiles = () => <AbsoluteFill style={{background:'#202020'}}>
  <svg width={0} height={0} style={{position:'absolute'}}><defs>
    <filter id="fx" x="-10%" y="-10%" width="120%" height="120%" colorInterpolationFilters="sRGB">
      <feTurbulence type="fractalNoise" baseFrequency="0.03" numOctaves={1} seed={7} result="lo"/>
      <feDisplacementMap in="SourceGraphic" in2="lo" scale={3} xChannelSelector="R" yChannelSelector="G"/>
    </filter>
  </defs></svg>
  <div style={{position:'absolute',left:0,top:64,width:320,height:64,filter:'url(#fx)'}}>
    <div style={{position:'absolute',left:60,width:80,height:64,background:'#ffcb00',transform:'translateY(-26px) rotate(-8deg)'}}/>
    <div style={{position:'absolute',left:180,width:80,height:64,background:'#e52524',transform:'translateY(26px) rotate(8deg)'}}/>
  </div>
</AbsoluteFill>;

registerRoot(() => <>
  <Composition id="Effects" component={Effects} fps={25} width={320} height={192} durationInFrames={40}/>
  <Composition id="Tiles" component={Tiles} fps={25} width={320} height={192} durationInFrames={8}/>
</>);
