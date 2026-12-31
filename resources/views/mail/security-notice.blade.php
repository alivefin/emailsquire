<x-mail::message>
# {{ $heading }}

{{ $what }}

@if ($detail !== null)
<x-mail::literal :value="$detail" />

@endif
{{ __('mail.security.when', ['time' => $time]) }}

{{ $from }}

{{ __('mail.security.not_you') }}
</x-mail::message>
