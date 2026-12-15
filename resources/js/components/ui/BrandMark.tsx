import { cx } from './cx';

/** The shield beside the product name: the favicon itself, so the tab and the page always show the same mark. */
export function BrandMark({ className }: { className?: string }) {
    return <img src="/favicon.svg" alt="" className={cx('flex-none', className)} />;
}
