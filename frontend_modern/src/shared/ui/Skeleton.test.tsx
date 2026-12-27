import { describe, expect, it } from 'vitest';
import { render, screen } from '@testing-library/react';
import { Skeleton } from './Skeleton';

describe('<Skeleton />', () => {
  it('renders the branded placeholder with sensible default classes', () => {
    render(<Skeleton />);
    const skeleton = screen.getByRole('status');
    expect(skeleton).toHaveClass(
      'animate-pulse',
      'bg-ink-100',
      'w-full',
      'h-4',
      'rounded-md',
    );
  });

  it('lets custom w / h / rounded props override the defaults', () => {
    render(<Skeleton w="w-32" h="h-24" rounded="rounded-full" />);
    const skeleton = screen.getByRole('status');
    expect(skeleton).toHaveClass('animate-pulse', 'bg-ink-100', 'w-32', 'h-24', 'rounded-full');
    expect(skeleton).not.toHaveClass('w-full');
    expect(skeleton).not.toHaveClass('h-4');
    expect(skeleton).not.toHaveClass('rounded-md');
  });

  it('exposes status semantics and an sr-only loading label for screen readers', () => {
    render(<Skeleton />);
    const skeleton = screen.getByRole('status');
    expect(skeleton).toHaveAttribute('aria-busy', 'true');
    expect(skeleton).toHaveAttribute('aria-live', 'polite');

    const label = screen.getByText('Loading…');
    expect(label.tagName).toBe('SPAN');
    expect(label).toHaveClass('sr-only');
    expect(skeleton).toContainElement(label);
  });

  it('merges a passed className instead of replacing the base classes', () => {
    render(<Skeleton className="mt-2 custom-skeleton" />);
    const skeleton = screen.getByRole('status');
    expect(skeleton).toHaveClass(
      'animate-pulse',
      'bg-ink-100',
      'w-full',
      'h-4',
      'rounded-md',
      'mt-2',
      'custom-skeleton',
    );
  });
});
