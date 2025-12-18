/**
 * Network configuration for Unlloo deployment
 *
 * This file contains network-specific addresses for:
 * - Chainlink USDC/USD Price Feed addresses
 * - USDC token addresses
 *
 * Source for price feeds: https://docs.chain.link/data-feeds/price-feeds/addresses
 */

export interface NetworkAddresses {
  priceFeed: string;
  usdc: string;
}

export const networkAddresses: Record<string, NetworkAddresses> = {
  // Ethereum Mainnet
  mainnet: {
    priceFeed: "0x8fFfFfd4AfB6115b954Bd326cbe7B4BA576818f6", // USDC/USD on Ethereum
    usdc: "0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48", // USDC on Ethereum
  },

  // Ethereum Sepolia Testnet
  sepolia: {
    priceFeed: "0xA2F78ab2355fe2f984D808B5CeE7FD0A93D5270E", // USDC/USD on Sepolia
    usdc: "0x1c7D4B196Cb0C7B01d743Fbc6116a902379C7238", // USDC on Sepolia
  },

  // Arbitrum Mainnet
  arbitrum: {
    priceFeed: "0x50834F3163758fcC1Df9973b6e91f0F0F0434aD3", // USDC/USD on Arbitrum
    usdc: "0xaf88d065e77c8cC2239327C5EDb3A432268e5831", // USDC on Arbitrum
  },

  // Arbitrum Sepolia Testnet
  arbitrumSepolia: {
    priceFeed: "0x0000000000000000000000000000000000000000", // TODO: Add Arbitrum Sepolia price feed
    usdc: "0x75faf114eafb1BDbe2F0316DF893fd58Ce87AAf7", // USDC on Arbitrum Sepolia
  },

  // Local networks (use zero address - deployer should deploy mock contracts)
  hardhat: {
    priceFeed: "0x0000000000000000000000000000000000000000",
    usdc: "0x0000000000000000000000000000000000000000",
  },
  localhost: {
    priceFeed: "0x0000000000000000000000000000000000000000",
    usdc: "0x0000000000000000000000000000000000000000",
  },
};

/**
 * Block time in milliseconds for each network
 * Using milliseconds to avoid precision issues with decimal seconds
 */
export const blockTimeMilliseconds: Record<string, number> = {
  hardhat: 1000, // 1 second = 1000ms
  localhost: 1000, // 1 second = 1000ms
  mainnet: 12000, // 12 seconds = 12000ms
  sepolia: 12000, // 12 seconds = 12000ms
  arbitrum: 250, // 0.25 seconds = 250ms
  arbitrumSepolia: 250, // 0.25 seconds = 250ms
};

/**
 * Convert block time from milliseconds to seconds for contract deployment
 */
export function getBlockTimeSeconds(networkName: string): number {
  const blockTimeMs = blockTimeMilliseconds[networkName] || 2000; // Default 2 seconds
  return blockTimeMs / 1000; // Convert to seconds
}
