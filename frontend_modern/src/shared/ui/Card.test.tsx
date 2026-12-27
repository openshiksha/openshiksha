import { describe, expect, it } from 'vitest';
import { render, screen } from '@testing-library/react';
import { Card } from './Card';

describe('<Card />', () => {
  it('renders children inside an os-card', () => {
    render(
      <Card>
        <span>Lesson summary</span>
      </Card>,
    );
    expect(screen.getByText('Lesson summary').closest('.os-card')).toBeInTheDocument();
  });

  it('applies padding by default', () => {
    render(<Card>Details</Card>);
    expect(screen.getByText('Details')).toHaveClass('p-6');
  });

  it('omits padding when padded is false', () => {
    render(<Card padded={false}>Preview</Card>);
    expect(screen.getByText('Preview')).not.toHaveClass('p-6');
  });

  it('merges className and forwards div props', () => {
    render(<Card className="extra-class" data-testid="summary" />);
    expect(screen.getByTestId('summary')).toHaveClass('os-card', 'extra-class');
  });
});
