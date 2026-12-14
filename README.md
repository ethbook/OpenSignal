# OpenSignal

**A public writing protocol on BNB Smart Chain.**

[Website](https://opensignalweb3.neocities.org/) · [Read the World Channel](https://opensignalweb3.neocities.org/?app=1#world) · [Whitepaper](OpenSignal-Whitepaper.pdf) · [Contract reference](https://opensignalweb3.neocities.org/#developers)

A writer publishes an essay under a chosen name. A year later, the website that hosted it closes. Can a reader still find the original words, distinguish them from later additions, and follow the discussion?

OpenSignal stores the text, its publishing address and the order of its additions in a single smart contract. Anyone can build a reader from that record. Writers can append a correction while keeping the passage that prompted it available to readers.

## Mainnet deployment

| Field | Value |
| --- | --- |
| Network | BNB Smart Chain · chain ID 56 |
| Contract | [`0x7285543835809967332878058960222233333984`](https://bscscan.com/address/0x7285543835809967332878058960222233333984#code) |
| Creation | [Block 138,682,629](https://bscscan.com/tx/0x13b0f59d8c2ce53f32e1d8adb26cec719a157ba0f57ece44d8266ced323515a7) |
| Token | OpenSignal · OSGN · 18 decimals |
| Source | [OpenSignal.sol](OpenSignal.sol) · [Sourcify verification](https://repo.sourcify.dev/56/0x7285543835809967332878058960222233333984/) |

This is the production deployment. An earlier mainnet test ending in `1131` had no users. No token migration is required.

## Read a publication independently

Take a content ID from the end of a [post link](https://opensignalweb3.neocities.org/?app=1#post/0xe47518bff2069f9583b75c04d8d1d4d43b004fdc98ae8e23ae1dff2de5ed7d5b). Use the following read-only calls at the same block to reconstruct a specific edition.

1. Call `getContent(contentId)` to read the author address, thread references and `partCount`.
2. Read the title with `getContentTitle(contentId)`.
3. Call `getContentBodyPart(contentId, index)` from index zero through `partCount - 1`. Concatenate the parts in order without adding separators.

To cite an edition, keep the chain ID, contract address, content ID, block number and segment range together.

## Publishing and OSGN

- Publishing a root post and appending text cost network gas in BNB. Neither requires OSGN.
- Authors set the price of a direct reply, which can be zero. A like costs one OSGN.
- Readers can promote a post or reply to the World Channel. The base promotion fee funds staking rewards, which depend on activity and can be zero.
- Supply starts at zero. Each eligible address can claim 5,000 OSGN once, up to 200,000 successful claims. The issuance ceiling is one billion OSGN.

**Privacy** · Text and wallet activity are public. A chosen name can protect a byline, but transactions may still link an address to a person. Publish only material you intend to remain public.

## Source and verification

The contract uses Solidity 0.8.30, the Shanghai EVM target, compilation via IR and the optimizer with 200 runs. The Solidity source carries the MIT license identifier. For bytecode reproduction, use the original source path, line endings and compiler inputs in the [verified build](https://repo.sourcify.dev/56/0x7285543835809967332878058960222233333984/). This repository uses a descriptive filename.

## Maintainer

I’m [ethbook](https://github.com/ethbook), the independent developer of OpenSignal.

I believe the freedom to publish includes the freedom to choose a name, to question what has been written, and to build another way to read it. My aim is simple. Years from now, a reader should still be able to find the words a writer chose, even if the original publisher, the interface and I are all gone.
