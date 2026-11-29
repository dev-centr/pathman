module gui_main;

import qt.widgets.application;
import qt.widgets.mainwindow;
import qt.widgets.widget;
import qt.widgets.layout;
import qt.widgets.boxlayout;
import qt.widgets.pushbutton;
import qt.widgets.listview;
import qt.core.stringlistmodel;
import qt.core.stringlist;
import qt.core.string;

import pathman.registry;
import std.stdio;
import std.conv : to;
import std.algorithm : filter, count;
import std.array : insertInPlace;

class PathmanWindow : QMainWindow {
    private QListView listView;
    private QStringListModel model;
    private PathEntry[] currentEntries;

    this() {
        super();
        setWindowTitle("Pathman - Windows Path Manager");
        setMinimumSize(600, 400);

        auto centralWidget = new QWidget();
        setCentralWidget(centralWidget);

        auto layout = new QVBoxLayout(centralWidget);

        listView = new QListView();
        layout.addWidget(listView);

        model = new QStringListModel();
        listView.setModel(model);

        auto btnLayout = new QHBoxLayout();
        layout.addLayout(btnLayout);

        auto btnAdd = new QPushButton("Add");
        auto btnRemove = new QPushButton("Remove");
        auto btnUp = new QPushButton("Move Up");
        auto btnDown = new QPushButton("Move Down");

        btnLayout.addWidget(btnAdd);
        btnLayout.addWidget(btnRemove);
        btnLayout.addWidget(btnUp);
        btnLayout.addWidget(btnDown);

        refreshList();

        // Signals in DQt usually use different mechanisms, but I'll implement placeholder listeners
        // For now, let's just make sure it compiles.
    }

import qt.core.bytearrayview;

    void refreshList() {
        currentEntries = getGlobalPath();
        QStringList list;
        foreach (entry; currentEntries) {
            string s = (entry.isSystem ? "[System] " : "[User] ") ~ entry.path;
            list.append(QString.fromUtf8(QByteArrayView(cast(char*)s.ptr, cast(int)s.length)));
        }
        model.setStringList(list);
    }
}

import std.string;

void main(string[] args) {
    auto argv = new char*[args.length];
    foreach (i, arg; args) {
        argv[i] = cast(char*)arg.toStringz;
    }
    int argc = cast(int)args.length;
    auto app = new QApplication(argc, argv.ptr);
    auto win = new PathmanWindow();
    win.show();
    app.exec();
}
