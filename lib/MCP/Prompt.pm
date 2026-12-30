package MCP::Prompt;
use Mojo::Base 'MCP::Primitive', -signatures;

has arguments   => sub { [] };
has code        => sub { die 'Prompt code not implemented' };
has description => 'Generic MCP prompt';
has name        => 'prompt';

sub call ($self, $args, $context) { return $self->_call($context, $args) }

sub entry ($self) {
  return $self->_entry({name => $self->name, description => $self->description, arguments => $self->arguments});
}

sub text_prompt ($self, $text, $options = {}) {
  my ($annotations, $description, $role) = @{$self->_options($options)}{qw(annotations description role)};
  my $content = {type => 'text', text => $self->_text($text)};
  $content->{annotations} = $annotations if $annotations;
  my $result = {messages => [{role => $role // 'user', content => $content}]};
  $result->{description} = $description if defined $description;
  return $result;
}

sub validate_input ($self, $args) {
  for my $arg (@{$self->arguments}) {
    next     unless $arg->{required};
    return 0 unless exists $args->{$arg->{name}};
  }
  return 1;
}

sub _type_check ($self, $result) {
  return $result if ref $result eq 'HASH' && (ref $result->{messages} eq 'ARRAY' || exists $result->{resultType});
  return $self->text_prompt($result);
}

1;

=encoding utf8

=head1 NAME

MCP::Prompt - Prompt container

=head1 SYNOPSIS

  use MCP::Prompt;

  my $prompt = MCP::Prompt->new;

=head1 DESCRIPTION

L<MCP::Prompt> is a container for prompts.

=head1 ATTRIBUTES

L<MCP::Prompt> implements the following attributes.

=head2 arguments

  my $args = $prompt->arguments;
  $prompt   = $prompt->arguments([{name => 'foo', description => 'Whatever', required => 1}]);

Arguments for the prompt.

=head2 code

  my $code = $prompt->code;
  $prompt  = $prompt->code(sub { ... });

Prompt code.

=head2 description

  my $description = $prompt->description;
  $prompt         = $prompt->description('A brief description of the prompt');

Description of the prompt.

=head2 name

  my $name = $prompt->name;
  $prompt  = $prompt->name('my_prompt');

Name of the Prompt.

=head1 METHODS

L<MCP::Prompt> inherits all methods from L<MCP::Primitive> and implements the following new ones.

=head2 call

  my $result = $prompt->call($args, $context);

Calls the prompt with the given arguments and context, returning a result. The result can be a promise or a direct
value.

=head2 entry

  my $entry = $prompt->entry;

The entry for this prompt in the C<prompts/list> result.

=head2 text_prompt

  my $result = $prompt->text_prompt('Some text');
  my $result = $prompt->text_prompt('Some text', {role => 'assistant'});

Returns a text prompt in the expected format. Hash and array references are encoded as JSON.

These options are currently available:

=over 2

=item annotations

  annotations => {audience => ['user']}

Annotations for the text.

=item description

  description => 'Mentor for Perl beginners'

Description of the prompt.

=item role

  role => 'assistant'

Role of the message, defaults to C<user>.

=back

=head2 validate_input

  my $bool = $prompt->validate_input($args);

Validates the input arguments. Returns true if all required arguments are present.

=head1 SEE ALSO

L<MCP>, L<https://mojolicious.org>, L<https://modelcontextprotocol.io>.

=cut
