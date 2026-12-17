// Production builds get this instead of demo.ts (see vite.config.ts), so no demo code or data ships.
export const DEMO_PASSWORD = ''
export const DEMO_CODE = ''
export const demoAccounts = (): { email: string; name: string; role: string; enrolled: boolean }[] => []
export function demoFetch(): Promise<Response> { throw new Error('demo backend not included') }
