using System;
using Avalonia.Data;
using Avalonia.Markup.Xaml;

namespace ClassIsland.Services;
//快捷授予string给应用
public sealed class LocExtension : MarkupExtension
{
    public string Key { get; }

    public LocExtension(string key)
    {
        Key = key;
    }

    public override object ProvideValue(
        IServiceProvider serviceProvider)
    {
        return new Binding($"[{Key}]")
        {
            Source = UiLocalizationService.Instance
        };
    }
}